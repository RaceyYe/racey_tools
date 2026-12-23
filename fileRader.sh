#!/bin/bash
# version 1.3 (2026-12-23): Record moves in a log and undo them with -r; add -n (dry run);
#                           single built-in parallel engine; stricter argument checks
# version 1.2 (2024-01-20): Add parallel processing with -j flag
#
# Requires bash >= 4.4

set -euo pipefail
unset CDPATH

#============================================================================
# DEFAULT VALUES
#============================================================================
readonly PROG="$(basename "$0")"
readonly LOG_NAME="fileRader_moves.tsv"   # written inside the output directory
readonly LOG_HEADER=$'raw_path\tcurrent_path'

base_dir="$PWD"
output_dir=""
create_output_dir=false
name_regex=""
max_depth=""
patterns=()
format="full"      # full | base
action="list"      # list | move | copy | reverse
dry_run=false
jobs=1
search_opts=()     # search options given by the user (not valid with --reverse)

#============================================================================
# HELPERS
#============================================================================
info() { printf '%s\n' "$*" >&2; }
warn() { printf '  Warning: %s\n' "$*" >&2; }
die()  { printf 'Error: %s\n' "$*" >&2; exit 1; }
usage_error() {
    printf 'Error: %s\nTry: %s --help\n' "$*" "$PROG" >&2
    exit 2
}

# True if the path exists, including as a broken symlink
exists() { [[ -e "$1" || -L "$1" ]]; }

usage() {
    cat << EOF
Usage:
    $PROG [SEARCH OPTIONS]                          list matching files
    $PROG [SEARCH OPTIONS] -O DIR [-P] {-m | -C}    move or copy them into DIR
    $PROG -O DIR -r                                 undo the moves into DIR

SEARCH OPTIONS:
    -b, --base-dir DIR       Directory to search (default: current directory)
    -p, --pattern GLOB...    Filename glob(s); quote them. Any may match (default: "*")
    -c, --contain REGEX      Also require the filename to match this regex
                             (plain text such as "sample" works as "contains")
    -d, --depth NUM          Maximum search depth (1 = only files directly in DIR)
    -o, --format MODE        Print 'full' paths (default) or 'base' names
                             (--option is accepted as the old name)

ACTIONS (choose at most one; default is to list):
    -m, --move               Move files into the output directory and record them
                             in DIR/$LOG_NAME
    -C, --copy               Copy files into the output directory
    -r, --reverse            Move every file recorded in DIR/$LOG_NAME
                             back to its raw path, then delete the log

ACTION OPTIONS:
    -O, --output-dir DIR     Output directory (required by -m, -C and -r)
    -P, --create-output      Create the output directory if it doesn't exist
    -j, --jobs NUM           Parallel transfers (default: 1; 0 = number of CPU cores)
    -n, --dry-run            Show what would be done without changing anything
    -h, --help               Show this help

NOTES:
    - Existing files are never overwritten; they are skipped with a warning.
    - Files land directly in DIR, so two files with the same name cannot both be
      moved/copied: the first (in sorted order) wins, the other stays in place.
    - The move log has two tab-separated columns: raw_path, current_path.
      Repeated moves into the same DIR add to it, and -r undoes all of them.
    - If some files cannot be restored, the log is kept with only those entries,
      so you can fix the cause and run -r again.
    - macOS/Windows metadata (._*, .DS_Store, Thumbs.db) is always ignored.
    - File lists go to stdout; messages go to stderr.

EXAMPLES:
    $PROG -p "*R1*.fq" "*R2*.fq" -o base
    $PROG -b /data/fastq -d 2 -p "*.fastq.gz" -c sample
    $PROG -b /data/raw -p "*.fq" -O /data/cleaned -P -m -n    # preview
    $PROG -b /data/raw -p "*.fq" -O /data/cleaned -P -m       # move
    $PROG -O /data/cleaned -r                                 # undo
    $PROG -p "*.fastq.gz" -O /data/backup -C -j 8
EOF
}

#============================================================================
# ARGUMENT PARSING
#============================================================================
set_action() {
    [[ "$action" == list || "$action" == "$1" ]] ||
        usage_error "--$action and --$1 cannot be used together"
    action="$1"
}

while [[ $# -gt 0 ]]; do
    # Accept --option=value as well as --option value
    if [[ "$1" == --*=* ]]; then
        set -- "${1%%=*}" "${1#*=}" "${@:2}"
    fi

    # Options that need a value
    case "$1" in
        -b|--base-dir|-c|--contain|-d|--depth|-p|--pattern|-o|--format|--option|-O|--output-dir|-j|--jobs)
            [[ $# -ge 2 && -n "$2" ]] || usage_error "$1 requires a value" ;;
    esac

    case "$1" in
        -b|--base-dir)          base_dir="$2";   search_opts+=("$1"); shift 2 ;;
        -c|--contain)           name_regex="$2"; search_opts+=("$1"); shift 2 ;;
        -d|--depth)             max_depth="$2";  search_opts+=("$1"); shift 2 ;;
        -o|--format|--option)   format="$2";     search_opts+=("$1"); shift 2 ;;
        -p|--pattern)
            search_opts+=("$1")
            [[ "$2" != -* ]] || usage_error "$1 requires a value"
            shift
            while [[ $# -gt 0 && "$1" != -* ]]; do
                patterns+=("$1")
                shift
            done
            ;;
        -O|--output-dir)        output_dir="$2"; shift 2 ;;
        -j|--jobs)              jobs="$2";       shift 2 ;;
        -P|--create-output)     create_output_dir=true; shift ;;
        -m|--move)              set_action move;        shift ;;
        -C|--copy)              set_action copy;        shift ;;
        -r|--reverse)           set_action reverse;     shift ;;
        -n|--dry-run)           dry_run=true;           shift ;;
        -h|--help)              usage; exit 0 ;;
        *)                      usage_error "Unknown argument: $1" ;;
    esac
done

#============================================================================
# VALIDATION
#============================================================================
[[ "$format" == full || "$format" == base ]] ||
    usage_error "--format must be 'full' or 'base', not '$format'"
[[ -z "$max_depth" || "$max_depth" =~ ^[0-9]+$ ]] ||
    usage_error "--depth must be a non-negative integer, not '$max_depth'"
[[ "$jobs" =~ ^[0-9]+$ ]] ||
    usage_error "--jobs must be a non-negative integer, not '$jobs'"
jobs=$((10#$jobs))

if [[ -n "$name_regex" ]]; then
    regex_status=0
    [[ "" =~ $name_regex ]] 2>/dev/null || regex_status=$?
    [[ $regex_status -ne 2 ]] || usage_error "--contain is not a valid regex: $name_regex"
fi

if [[ "$action" != list && -z "$output_dir" ]]; then
    usage_error "--$action requires -O/--output-dir"
fi
if [[ "$create_output_dir" == true && "$action" != move && "$action" != copy ]]; then
    usage_error "--create-output only applies to --move or --copy"
fi
if [[ "$action" == reverse && ${#search_opts[@]} -gt 0 ]]; then
    usage_error "--reverse restores everything in the log; it cannot be combined with ${search_opts[*]}"
fi

if [[ $jobs -eq 0 ]]; then
    jobs=$(nproc 2>/dev/null || sysctl -n hw.ncpu 2>/dev/null || echo 4)
fi
[[ ${#patterns[@]} -gt 0 ]] || patterns=("*")

#============================================================================
# TRANSFER ENGINE
#============================================================================
# Works on two parallel arrays, src[i] -> dst[i], and fills done_ok[i] for each
# transfer that succeeded. Each transfer runs as a background job, which ignores
# Ctrl-C: on interrupt no new transfer starts and running ones finish, so no
# truncated file is left behind.
src=()
dst=()
done_ok=()
failed=0
interrupted=false
tmp_dir=""
trap '[[ -z "$tmp_dir" ]] || rm -rf "$tmp_dir"' EXIT

on_interrupt() {
    interrupted=true
    trap - INT TERM    # a second Ctrl-C stops the script immediately
    info "Interrupted: waiting for running transfers to finish..."
}

transfer_one() {
    local cmd="$1" from="$2" to="$3" fail_marker="$4"
    if [[ ! -d "${to%/*}/" ]] && ! mkdir -p -- "${to%/*}/"; then
        : > "$fail_marker"
    # -n: never overwrite. Some versions report success when they skip a file,
    # so for a move also check that the source is gone.
    elif "$cmd" -n -- "$from" "$to" && { [[ "$cmd" == cp ]] || ! exists "$from"; }; then
        info "  $from -> $to"
        return
    else
        : > "$fail_marker"
    fi
    info "  Error: $cmd failed: $from -> $to"
}

run_transfers() {
    local cmd="$1" i started=0 running=0
    tmp_dir=$(mktemp -d)
    trap on_interrupt INT TERM

    for i in "${!src[@]}"; do
        if [[ $running -ge $jobs ]]; then
            wait -n || true
            running=$((running - 1))
        fi
        [[ "$interrupted" == false ]] || break
        transfer_one "$cmd" "${src[i]}" "${dst[i]}" "$tmp_dir/$i" &
        running=$((running + 1))
        started=$((started + 1))
    done
    wait || true
    [[ "$interrupted" == false ]] || wait || true    # the signal cut the first wait short
    trap - INT TERM

    for ((i = 0; i < started; i++)); do
        if [[ -e "$tmp_dir/$i" ]]; then
            failed=$((failed + 1))
        else
            done_ok[i]=1
        fi
    done
}

print_plan() {
    local i
    for i in "${!src[@]}"; do
        info "  ${src[i]} -> ${dst[i]}"
    done
}

finish() {
    [[ "$interrupted" == false ]] || exit 130
    [[ $failed -eq 0 ]] || exit 1
    exit 0
}

#============================================================================
# MOVE LOG
#============================================================================
# Replace the log with the given lines, or delete it if there are none
rewrite_log() {
    if [[ $# -eq 0 ]]; then
        rm -f -- "$log_file"
    else
        printf '%s\n' "$LOG_HEADER" "$@" > "$log_file.tmp"
        mv -f -- "$log_file.tmp" "$log_file"
    fi
}

read_log() {    # fills log_lines
    local header
    { IFS= read -r header && mapfile -t log_lines; } < "$log_file" || true
    [[ "${header:-}" == "$LOG_HEADER" ]] || die "Not a $PROG move log: $log_file"
}

# The log is written before any file moves, so even a killed run can be undone
log_planned_moves() {
    local i
    if [[ -s "$log_file" ]]; then
        read_log    # refuse to append to an unrelated file
    else
        printf '%s\n' "$LOG_HEADER" > "$log_file" || die "Cannot write $log_file"
    fi
    for i in "${!src[@]}"; do
        printf '%s\t%s\n' "${src[i]}" "${dst[i]}"
    done >> "$log_file" || die "Cannot write $log_file"
}

# Remove this run's entries for files that did not move
drop_unmoved_from_log() {
    local i line keep=()
    local -A unmoved=()
    for i in "${!src[@]}"; do
        [[ -n "${done_ok[i]:-}" ]] || unmoved["${src[i]}"$'\t'"${dst[i]}"]=1
    done
    [[ ${#unmoved[@]} -gt 0 ]] || return 0
    read_log
    for line in "${log_lines[@]}"; do
        [[ -n "${unmoved[$line]:-}" ]] || keep+=("$line")
    done
    rewrite_log "${keep[@]}"
}

#============================================================================
# REVERSE
#============================================================================
reverse_moves() {
    local i line raw current keep=() conflicts=0 missing=0
    local -A claimed=()

    [[ -f "$log_file" ]] || die "No move log found: $log_file"
    read_log

    # Newest first, so that the latest record of a path takes precedence
    for ((i = ${#log_lines[@]} - 1; i >= 0; i--)); do
        line="${log_lines[i]}"
        raw="${line%%$'\t'*}"
        current="${line#*$'\t'}"
        [[ "$line" == /*$'\t'/* ]] || die "Malformed entry at $log_file:$((i + 2))"

        if [[ -n "${claimed[c:$current]:-}" || -n "${claimed[r:$raw]:-}" ]]; then
            continue    # superseded by a newer entry; settled after the transfers
        elif ! exists "$current"; then
            # Raw path present: already back in place, nothing to do
            exists "$raw" || { warn "Missing, cannot restore: $current"; missing=$((missing + 1)); }
        elif exists "$raw"; then
            warn "Raw path is occupied, not restoring: $raw"
            conflicts=$((conflicts + 1))
        else
            claimed["c:$current"]=1
            claimed["r:$raw"]=1
            src+=("$current")
            dst+=("$raw")
        fi
    done

    info "=== Reverse: ${#src[@]} file(s) to restore from $log_file ==="
    if [[ "$dry_run" == true ]]; then
        print_plan
        info "Dry run: nothing was changed"
        exit 0
    fi
    run_transfers mv

    # Keep only entries that are still not back at their raw path
    for line in "${log_lines[@]}"; do
        raw="${line%%$'\t'*}"
        current="${line#*$'\t'}"
        if exists "$current" || ! exists "$raw"; then
            keep+=("$line")
        fi
    done
    rewrite_log "${keep[@]}"

    info ""
    info "=== Summary ==="
    info "Restored: ${#done_ok[@]}, occupied: $conflicts, missing: $missing, failed: $failed"
    if [[ ${#keep[@]} -eq 0 ]]; then
        info "Move log deleted: $log_file"
    else
        info "Move log kept with ${#keep[@]} unrestored entries: $log_file"
        failed=$((failed + conflicts + missing))
    fi
    finish
}

#============================================================================
# RESOLVE DIRECTORIES
#============================================================================
if [[ -n "$output_dir" ]]; then
    [[ "$output_dir" == /* ]] || output_dir="$PWD/$output_dir"
    if [[ ! -d "$output_dir" ]]; then
        ! exists "$output_dir" || die "Output path is not a directory: $output_dir"
        if [[ "$create_output_dir" == false ]]; then
            [[ "$action" != move && "$action" != copy ]] ||
                die "Output directory does not exist: $output_dir (use -P to create it)"
            die "Output directory does not exist: $output_dir"
        fi
    else
        resolved="$(cd -- "$output_dir" 2>/dev/null && pwd)" || die "Cannot access directory: $output_dir"
        output_dir="$resolved"
    fi
fi
log_file="$output_dir/$LOG_NAME"

[[ "$action" != reverse ]] || reverse_moves

resolved="$(cd -- "$base_dir" 2>/dev/null && pwd)" || die "Cannot access directory: $base_dir"
base_dir="$resolved"

#============================================================================
# FIND FILES
#============================================================================
info "=== File Search ==="
info "Search directory: $base_dir${max_depth:+ (max depth $max_depth)}"
info "Patterns: ${patterns[*]}${name_regex:+ | filename matches: $name_regex}"
[[ "$action" == list ]] || info "Action: $action to $output_dir (jobs: $jobs)"
info ""

find_args=(-H "$base_dir")
[[ -z "$max_depth" ]] || find_args+=(-maxdepth "$max_depth")
find_args+=(-type f ! -name '._*' ! -name .DS_Store ! -name Thumbs.db ! -name "$LOG_NAME" '(')
for i in "${!patterns[@]}"; do
    [[ $i -eq 0 ]] || find_args+=(-o)
    find_args+=(-name "${patterns[i]}")
done
find_args+=(')' -print0)

mapfile -d '' -t candidates < <(find "${find_args[@]}" | sort -z)
wait "$!" || warn "The search reported errors; results may be incomplete"

files=()
for path in "${candidates[@]}"; do
    name="${path##*/}"
    [[ -z "$name_regex" || "$name" =~ $name_regex ]] || continue
    # Files already in the output directory have nowhere to go
    [[ "$action" == list || "${path%/*}" != "$output_dir" ]] || continue
    files+=("$path")
    if [[ "$format" == base ]]; then printf '%s\n' "$name"; else printf '%s\n' "$path"; fi
done
info "Files found: ${#files[@]}"

if [[ "$action" == list ]]; then
    [[ -z "$output_dir" ]] || info "Listed only: add -m to move or -C to copy"
    exit 0
fi

#============================================================================
# MOVE / COPY
#============================================================================
skipped=0
declare -A planned=()
for path in "${files[@]}"; do
    target="$output_dir/${path##*/}"
    if [[ "$action" == move && "$path$target" == *[$'\t\n']* ]]; then
        warn "Tab or newline in path cannot be logged, skipping: $path"
    elif exists "$target"; then
        warn "Destination exists, skipping: $path"
    elif [[ -n "${planned[$target]:-}" ]]; then
        warn "Same name as ${planned[$target]}, skipping: $path"
    else
        planned["$target"]="$path"
        src+=("$path")
        dst+=("$target")
        continue
    fi
    skipped=$((skipped + 1))
done

if [[ "$dry_run" == true ]]; then
    info "Would $action ${#src[@]} file(s), skip $skipped:"
    print_plan
    info "Dry run: nothing was changed"
    exit 0
fi

if [[ ${#src[@]} -gt 0 ]]; then
    mkdir -p -- "$output_dir" || die "Cannot create output directory: $output_dir"
    if [[ "$action" == move ]]; then
        log_planned_moves
        run_transfers mv
        drop_unmoved_from_log
    else
        run_transfers cp
    fi
fi

#============================================================================
# SUMMARY
#============================================================================
info ""
info "=== Summary ==="
info "Done ($action): ${#done_ok[@]}, skipped: $skipped, failed: $failed"
if [[ "$action" == move && ${#done_ok[@]} -gt 0 ]]; then
    info "Move log: $log_file"
    info "Undo with: $PROG -O $(printf '%q' "$output_dir") -r"
fi
finish
