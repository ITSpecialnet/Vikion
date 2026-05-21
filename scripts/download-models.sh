#!/bin/sh
# =============================================================================
# Vikion model downloader.
#
# Scans environment for variables of the form MODEL_<NAME>_URL and
# MODEL_<NAME>_FILENAME pairs, then downloads each model to $MODELS_DIR.
#
# Behavior:
#   - Idempotent: existing non-empty files are skipped.
#   - Resumable: partial downloads continue with curl -C -.
#   - Fail-fast: any failed download exits non-zero so dependent
#     services do not start.
#
# Required environment variables:
#   MODELS_DIR              Target directory for downloaded models.
#
# Per-model variables (any number of NAME suffixes are supported):
#   MODEL_<NAME>_URL        Source URL (HTTP/HTTPS).
#   MODEL_<NAME>_FILENAME   Target filename inside $MODELS_DIR.
# =============================================================================

set -eu

MODELS_DIR="${MODELS_DIR:-/models}"

log() {
    # Timestamped log line to stdout.
    printf '[models-init %s] %s\n' "$(date -u '+%Y-%m-%dT%H:%M:%SZ')" "$*"
}

err() {
    # Timestamped error line to stderr.
    printf '[models-init %s] ERROR: %s\n' "$(date -u '+%Y-%m-%dT%H:%M:%SZ')" "$*" >&2
}

if [ ! -d "$MODELS_DIR" ]; then
    log "Creating models directory: $MODELS_DIR"
    mkdir -p "$MODELS_DIR"
fi

# Collect all MODEL_*_URL variable names from the environment.
# Using `env` keeps this POSIX-portable instead of relying on bash-only
# parameter expansion such as ${!VAR}.
model_vars=$(env | awk -F= '/^MODEL_[A-Za-z0-9_]+_URL=/ { print $1 }' | sort -u)

if [ -z "$model_vars" ]; then
    err "No MODEL_*_URL variables found. Nothing to download."
    err "Define at least one pair, e.g. MODEL_LLM_URL and MODEL_LLM_FILENAME."
    exit 1
fi

downloaded=0
skipped=0
total=0

for url_var in $model_vars; do
    total=$((total + 1))

    # Derive the matching FILENAME variable: MODEL_<NAME>_URL -> MODEL_<NAME>_FILENAME
    name=$(printf '%s' "$url_var" | sed -e 's/^MODEL_//' -e 's/_URL$//')
    filename_var="MODEL_${name}_FILENAME"

    # Resolve variable values via `eval` because POSIX sh has no indirect expansion.
    url=$(eval "printf '%s' \"\${$url_var:-}\"")
    filename=$(eval "printf '%s' \"\${$filename_var:-}\"")

    if [ -z "$url" ]; then
        err "$url_var is empty. Skipping."
        exit 1
    fi

    if [ -z "$filename" ]; then
        err "$filename_var is not set or empty. Each MODEL_*_URL needs a matching MODEL_*_FILENAME."
        exit 1
    fi

    target="$MODELS_DIR/$filename"

    log "Model '$name' -> $target"

    if [ -s "$target" ]; then
        size=$(wc -c < "$target" | tr -d ' ')
        log "  Already present ($size bytes). Skipping."
        skipped=$((skipped + 1))
        continue
    fi

    log "  Downloading from: $url"

    # --fail               : non-2xx -> exit code != 0
    # --location           : follow redirects (HuggingFace uses them)
    # --retry / --retry-delay : transient network resilience
    # --continue-at -      : resume partial downloads
    # --progress-bar       : compact progress output suitable for container logs
    if ! curl \
        --fail \
        --location \
        --retry 5 \
        --retry-delay 5 \
        --retry-connrefused \
        --continue-at - \
        --progress-bar \
        --output "$target" \
        "$url"; then
        err "Failed to download model '$name' from $url"
        # Remove partial files so the next attempt re-validates from scratch
        # only if the file is empty; otherwise keep it for resume.
        if [ -f "$target" ] && [ ! -s "$target" ]; then
            rm -f "$target"
        fi
        exit 1
    fi

    if [ ! -s "$target" ]; then
        err "Downloaded file '$target' is empty."
        rm -f "$target"
        exit 1
    fi

    size=$(wc -c < "$target" | tr -d ' ')
    log "  Done ($size bytes)."
    downloaded=$((downloaded + 1))
done

log "Summary: $total model(s) processed, $downloaded downloaded, $skipped already present."
log "All models are ready in $MODELS_DIR."
