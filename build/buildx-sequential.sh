#!/bin/bash
# Docker buildx SEQUENTIAL builder across 4 dependency layers
# Builds one target at a time (NOT parallel) to maintain order and simplicity

set -e

# Disable buildx fs entitlement prompt. roundcube is the only target with
# external named build-contexts (../roundcube-skin-*); without this, buildx
# prompts "grant requested privileges? [y/N]" on the tty, which backgrounds the
# proc (SIGTTIN) when stdout/stderr are redirected to per-target logs and the
# build fails non-interactively with "ERROR: additional privileges requested".
# See memory/eilandert/dockerized/issues.md (2026-06-11).
export BUILDX_BAKE_ENTITLEMENTS_FS=0

# Shared mailstrix release-version resolution (gh -> git fallback), also used by
# daily.sh — single source of truth.
# shellcheck source=lib-release.sh
source "$(dirname "${BASH_SOURCE[0]}")/lib-release.sh"
# shellcheck source=lib-runlogs.sh
source "$(dirname "${BASH_SOURCE[0]}")/lib-runlogs.sh"

# Colors for output
RED='\033[0;31m'
GREEN='\033[0;32m'
YELLOW='\033[1;33m'
BLUE='\033[0;34m'
CYAN='\033[0;36m'
NC='\033[0m' # No Color

# QEMU source builds need more time than native builds; keep hung builds bounded.
# GNU timeout duration; set 0 to disable the limit for an exhaustive local run.
BUILD_TIMEOUT="${BUILD_TIMEOUT:-4h}"

log_info() {
    echo -e "${GREEN}[INFO]${NC} $1"
}

log_error() {
    echo -e "${RED}[ERROR]${NC} $1" >&2
}

log_warning() {
    echo -e "${YELLOW}[WARN]${NC} $1"
}

log_build() {
    echo -e "${CYAN}[BUILD]${NC} $1"
}

# Format seconds into human readable format (HH:MM:SS)
format_time() {
    local seconds=$1
    local hours=$((seconds / 3600))
    local minutes=$(((seconds % 3600) / 60))
    local secs=$((seconds % 60))
    printf "%02d:%02d:%02d" $hours $minutes $secs
}

# PUSH gate.
#   - Explicit override: PUSH=1 / PUSH=0 in the environment wins.
#   - Default: enabled on the build host (hostname == "build"), disabled elsewhere.
# Set LOAD=1 (mutually exclusive with PUSH) to load images into the local docker
# daemon so they can be `docker run` on a dev box.
PUSH_ARG=""
if [[ -n "${PUSH:-}" ]]; then
    if [[ "$PUSH" == "1" || "$PUSH" == "true" ]]; then
        PUSH_ARG="--push"
        log_info "Push enabled (PUSH=$PUSH)"
    else
        log_info "Push explicitly disabled (PUSH=$PUSH)"
    fi
elif [ "$(uname -n)" == "build" ]; then
    PUSH_ARG="--push"
    log_info "Push enabled (build host)"
else
    log_warning "Running on $(uname -n), push disabled (set PUSH=1 to override)"
fi

if [[ -z "$PUSH_ARG" && "${LOAD:-0}" == "1" ]]; then
    PUSH_ARG="--load"
    log_info "Load enabled — images will be imported into the local docker daemon"
fi

# Ensure all git submodules are present + checked out before anything reads them.
# Several targets bake their source from nested submodules (olefied, mailstrix,
# rspamd-dcc-razor-pyzor); a host with an empty or stale submodule checkout would
# build missing/outdated code. generate.sh (below) reads these trees, so sync
# first and hard-fail if it can't.
#   DOCKERIZED_SUBMODULE_REMOTE=1  → pull each submodule's tracked-branch tip
#                                    (latest code) instead of the recorded pin.
#   DOCKERIZED_NO_SUBMODULE_SYNC=1 → skip entirely (offline builds).
if [[ "${DOCKERIZED_NO_SUBMODULE_SYNC:-0}" != "1" ]]; then
    _SM_ROOT="$(git -C "$(dirname "${BASH_SOURCE[0]}")" rev-parse --show-toplevel 2>/dev/null)"
    if [[ -n "$_SM_ROOT" ]]; then
        _SM_REMOTE=""
        [[ "${DOCKERIZED_SUBMODULE_REMOTE:-0}" == "1" ]] && _SM_REMOTE="--remote"
        log_info "Syncing git submodules (recursive${_SM_REMOTE:+, remote tips})..."
        git -C "$_SM_ROOT" submodule sync --recursive >/dev/null 2>&1 || true
        if ! git -C "$_SM_ROOT" submodule update --init --recursive $_SM_REMOTE; then
            log_error "git submodule update failed — sources may be missing/stale"
            exit 1
        fi
    else
        log_warning "Not a git checkout — skipping submodule sync"
    fi
fi

# Remote aptly sync — track failure so it shows up in the final summary
# instead of silently letting the rest of the run use stale packages.
APTLY_SYNC_OK=1
log_info "Syncing with remote aptly server..."
if ! ssh -p 8889 aptly@192.168.178.3 /aptly/scripts/daily.sh; then
    log_warning "Remote aptly sync failed — continuing with possibly stale packages"
    APTLY_SYNC_OK=0
fi

# Track last run
date > /tmp/dockerized.lastrun

# Generate dockerfiles and prepare other things
log_info "Generating Dockerfiles..."
if ! ./generate.sh; then
    log_error "generate.sh failed"
    exit 1
fi

# Change to parent directory for docker buildx
SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
PROJECT_ROOT="$(dirname "$SCRIPT_DIR")"
BUILD_DIR="$SCRIPT_DIR"
cd "$PROJECT_ROOT"

# Fail fast if the PHP list in config.sh and docker-bake.hcl's PHP_MATRIX have
# drifted — otherwise the matrix would build a version the Dockerfiles lack (or
# vice versa) 90 minutes into the run. Skip gracefully if the check is absent.
if [[ -x "$SCRIPT_DIR/check-matrix-sync.sh" ]]; then
    "$SCRIPT_DIR/check-matrix-sync.sh"
fi
python3 "$PROJECT_ROOT/ci/test_platforms.py"

# Persistent build cache directory - shared across all targets and runs
DEFAULT_CACHE_ROOT="${XDG_CACHE_HOME:-${HOME:-/tmp}/.cache}"
CACHE_DIR="${BUILDX_CACHE_DIR:-$DEFAULT_CACHE_ROOT/dockerized-buildx}"
mkdir -p "$CACHE_DIR"
log_info "Using build cache: $CACHE_DIR"

# The docker CLI injects its configured proxy into every build; when that proxy
# is down each apt step fails with "Unable to connect" and the run produces
# dozens of misleading per-target failures. Stop before building instead.
BUILD_PROXY="$(docker_build_proxy)"
if ! check_build_proxy "$BUILD_PROXY"; then
    log_error "Build proxy $BUILD_PROXY is down (docker config proxies.default) — start it and rerun"
    exit 1
fi

# Drop the previous run's per-target logs so `tail -f` shows only this run.
clear_target_logs /tmp

# Create (or reuse) a named buildx builder. Named so we can clean up exactly
# what we created, and so concurrent runs don't trip over each other.
BUILDER_NAME="${BUILDX_BUILDER:-dockerized-build}"
log_info "Preparing buildx builder: $BUILDER_NAME"
if ! docker buildx inspect "$BUILDER_NAME" >/dev/null 2>&1; then
    docker buildx create --name "$BUILDER_NAME" --use >/dev/null
else
    docker buildx use "$BUILDER_NAME"
fi

# NOTE: previously this script ran `docker system prune -f -a` before and
# after the loop. That nukes every image on the host (hostile to anything
# else running on this machine) and forces a full re-pull of the official
# ubuntu/debian bases every run. Cache lives in $CACHE_DIR; let buildkit
# manage its own state. Set DOCKERIZED_PRUNE=1 to opt back in.
if [[ "${DOCKERIZED_PRUNE:-0}" == "1" ]]; then
    log_warning "DOCKERIZED_PRUNE=1 — running 'docker system prune -f -a'"
    docker system prune -f -a 2>/dev/null || true
fi

# Build targets organized by dependency layer, DERIVED from the layer groups in
# docker-bake.hcl (the single source of truth). Each `layerN-*` bake group lists
# the targets/sub-groups for one dependency tier; we expand it to its leaf
# targets with `bake --print`. Adding a target to a layer group in the HCL is all
# that's needed to include it in the daily — no edit here.
#   Layer 1: base images (FROM official upstream only)
#   Layer 2: PHP-FPM (56/74/80/82/84/85/86/multi) + databases
#   Layer 3: web servers WITH PHP (nginx/angie/apache × PHP versions)
#   Layer 4: bare web servers + mail/db-less services
declare -a LAYER_GROUPS=(
    "layer1-base"
    "layer2-phpfpm-db"
    "layer3-webphp"
    "layer4-services"
)
# Resolve a layer group to its leaf targets by walking the group tree in the
# bake --print output. We must NOT use `.target | keys`: that also lists each
# target's transitive build-context dependencies (e.g. nginx-php FROM phpfpm),
# which would rebuild lower layers in the wrong tier. The `.group` map only
# holds declared membership, so recursing group->group->target yields exactly
# the tier's own targets.
LAYER_LEAVES_JQ='.group as $g | def leaves($n): if ($g[$n]) then ($g[$n].targets[] | leaves(.)) else $n end; [leaves($root)] | unique | join(" ")'
declare -a LAYERS=()
for lg in "${LAYER_GROUPS[@]}"; do
    layer_targets="$(docker buildx bake -f "$PROJECT_ROOT/docker-bake.hcl" --print "$lg" 2>/dev/null \
        | jq -r --arg root "$lg" "$LAYER_LEAVES_JQ")"
    if [[ -z "$layer_targets" ]]; then
        log_error "Layer group '$lg' resolved to no targets — check docker-bake.hcl"
        exit 1
    fi
    LAYERS+=("$layer_targets")
done

echo ""
log_info "========================================="
log_info "SEQUENTIAL BUILD MODE (One target at a time)"
log_info "========================================="
echo ""

FAILED=0
SUCCESS=0
SKIPPED=0
UNBOUND_SKIPPED=0
TOTAL_TARGETS=0
CURRENT_TARGET_NUM=0
BUILD_START_TIME=$(date +%s)
declare -a FAILED_TARGETS=()
declare -a SUCCEEDED_TARGETS=()

# Calculate total targets
for LAYER in "${LAYERS[@]}"; do
    for target in $LAYER; do
        TOTAL_TARGETS=$((TOTAL_TARGETS+1))
    done
done

log_info "Total targets to build: $TOTAL_TARGETS"
log_info "Estimated time: ~90-120 minutes (30s-1m per target)"
echo ""

echo "========================================="
log_info "MONITORING:"
echo "========================================="
log_info "Watch progress in another terminal:"
log_info "  tail -f /tmp/buildx-target-*.log"
log_info "Or count completed targets:"
log_info "  ls /tmp/buildx-target-*.log | wc -l"
echo ""

LAYER_NUM=1
for LAYER in "${LAYERS[@]}"; do
    layer_size=0
    for target in $LAYER; do
        layer_size=$((layer_size+1))
    done
    
    echo "========================================="
    log_info "Layer $LAYER_NUM ($layer_size targets)"
    echo "========================================="
    echo ""
    
    TARGET_IN_LAYER=0
    for TARGET in $LAYER; do
        TARGET_IN_LAYER=$((TARGET_IN_LAYER+1))
        CURRENT_TARGET_NUM=$((CURRENT_TARGET_NUM+1))
        TARGET_START_TIME=$(date +%s)
        
        # Progress display
        pct=$((CURRENT_TARGET_NUM * 100 / TOTAL_TARGETS))
        log_build "[$CURRENT_TARGET_NUM/$TOTAL_TARGETS ($pct%)] Layer $LAYER_NUM, Target $TARGET_IN_LAYER/$layer_size: $TARGET"

        # mailstrix needs a non-empty VERSION (Dockerfile.release's
        # `test -n "${VERSION}"` guard). daily.sh normally exports MAILSTRIX_RELEASE,
        # but a direct `buildx-sequential.sh` call (or a gh hiccup) can leave it
        # empty — then bake would pass VERSION="" and the target aborts, counting as
        # a failure. Resolve it here as a self-contained last resort (gh → git tag),
        # and only if BOTH fail skip the target cleanly instead of building broken.
        if [[ "$TARGET" == "debian-mailstrix" ]]; then
            if [[ -z "${MAILSTRIX_RELEASE:-}" ]]; then
                MAILSTRIX_RELEASE="$(resolve_mailstrix_release "$PROJECT_ROOT/src/mailstrix")"
                export MAILSTRIX_RELEASE
            fi
            if [[ -z "$MAILSTRIX_RELEASE" ]]; then
                log_warning "Skipping $TARGET — could not resolve MAILSTRIX_RELEASE (gh + git tag both empty)"
                continue
            fi
            log_info "  mailstrix VERSION=$MAILSTRIX_RELEASE"
        fi

        # mailstrix:testing is a ~30 min source build per arch that only changes
        # when main moves (rules refresh at runtime via strixd's daily poll).
        # When pushing, never publish it unbound: MAILSTRIX_MAIN_REF must be a
        # 40-hex SHA or the target is skipped with a warning (even with FORCE).
        # Otherwise skip it only if the published image has the FULL identity:
        # every platform labelled with the resolved main SHA AND `strixd version`
        # == testing-<sha12> (verify_testing_identity). A revision label alone is
        # not enough: an image published before VERSION was pinned, or one that
        # failed the post-push check, may carry the current SHA yet be wrong.
        # MAILSTRIX_TESTING_FORCE=1 rebuilds regardless (e.g. after changing
        # this target's build args in docker-bake.hcl).
        TESTING_IMAGE=""
        TESTING_PLATFORMS=()
        if [[ "$TARGET" == "debian-mailstrix-testing" ]]; then
            case "$(testing_prebuild_decision "$PUSH_ARG" "${MAILSTRIX_TESTING_FORCE:-0}" "${MAILSTRIX_MAIN_REF:-}")" in
            unbound)
                log_warning "Skipping $TARGET — MAILSTRIX_MAIN_REF='${MAILSTRIX_MAIN_REF:-}' is not a 40-hex commit SHA; refusing to publish an unbound :testing"
                SKIPPED=$((SKIPPED+1))
                UNBOUND_SKIPPED=$((UNBOUND_SKIPPED+1))
                echo ""
                continue
                ;;
            esac
            # Inspect exactly the tag and platforms bake will publish. Check each
            # producer's status; on any failure the platform list stays empty
            # and the identity check refuses to skip.
            if [[ "$PUSH_ARG" == "--push" ]] \
                && TESTING_BAKE="$(docker buildx bake -f "$PROJECT_ROOT/docker-bake.hcl" \
                    --print "$TARGET" 2>/dev/null)" \
                && TESTING_IMAGE="$(jq -r '.target[].tags[0] // empty' <<<"$TESTING_BAKE")" \
                && TESTING_PLATFORM_LIST="$(jq -r '[.target[].platforms[]?] | join(" ")' \
                    <<<"$TESTING_BAKE")"; then
                read -r -a TESTING_PLATFORMS <<<"$TESTING_PLATFORM_LIST"
            fi
            if [[ "$PUSH_ARG" == "--push" && "${MAILSTRIX_TESTING_FORCE:-0}" != "1" \
                  && -n "$TESTING_IMAGE" ]] \
                && verify_testing_identity "${MAILSTRIX_MAIN_REF:-}" "$TESTING_IMAGE" \
                    "${TESTING_PLATFORMS[@]}"; then
                log_info "  ↷ SKIPPED — $TESTING_IMAGE already built from main ${MAILSTRIX_MAIN_REF:0:7} (${TESTING_PLATFORMS[*]})"
                SKIPPED=$((SKIPPED+1))
                echo ""
                continue
            fi
        fi
        
        # Individual log per target
        TARGET_LOG="/tmp/buildx-target-$TARGET.log"
        rm -f "$TARGET_LOG"
        
        # ARM64 builds under QEMU, especially source builds, can exceed 30 minutes.
        # Tag the cache per target: an untagged local cache keeps one "latest"
        # ref, so each export would drop every earlier target's cache and the
        # next run rebuilds everything (QEMU arm64 included) from scratch.
        if timeout --kill-after=60s "$BUILD_TIMEOUT" docker buildx bake -f "$PROJECT_ROOT/docker-bake.hcl" \
        --builder "$BUILDER_NAME" \
        --set "*.cache-from=type=local,src=$CACHE_DIR,tag=$TARGET" \
        --set "*.cache-to=type=local,dest=$CACHE_DIR,mode=max,tag=$TARGET" \
        --progress=plain \
        ${PUSH_ARG} $TARGET > "$TARGET_LOG" 2>&1; then
            
            TARGET_ELAPSED=$(($(date +%s) - TARGET_START_TIME))
            # A pushed :testing must prove it is the main commit we resolved
            # (revision label + `strixd version`); otherwise count it FAILED so
            # the daily alerts. Unreachable registry counts as a mismatch.
            if [[ "$TARGET" == "debian-mailstrix-testing" && "$PUSH_ARG" == "--push" ]] \
                && ! verify_testing_identity "${MAILSTRIX_MAIN_REF:-}" "${TESTING_IMAGE:-}" \
                    "${TESTING_PLATFORMS[@]}" 2>>"$TARGET_LOG"; then
                log_error "  ✗ FAILED identity check: ${TESTING_IMAGE:-?} is not main ${MAILSTRIX_MAIN_REF:0:12} ($(testing_version "${MAILSTRIX_MAIN_REF:-}"))"
                log_error "  Full log: $TARGET_LOG"
                printf '\nERROR: pushed image identity does not match %s\n' "${MAILSTRIX_MAIN_REF:-}" >> "$TARGET_LOG"
                FAILED=$((FAILED+1))
                FAILED_TARGETS+=("$TARGET")
            else
                SUCCESS=$((SUCCESS+1))
                SUCCEEDED_TARGETS+=("$TARGET")
                log_info "  ✓ SUCCESS ($(format_time $TARGET_ELAPSED))"
            fi
            
        else
            EXIT_CODE=$?
            TARGET_ELAPSED=$(($(date +%s) - TARGET_START_TIME))
            if [ "$EXIT_CODE" -eq 124 ]; then
                log_error "  ✗ TIMEOUT (limit $BUILD_TIMEOUT / $(format_time "$TARGET_ELAPSED"))"
                printf '\nTIMEOUT: build exceeded %s\n' "$BUILD_TIMEOUT" >> "$TARGET_LOG"
            else
                log_error "  ✗ FAILED ($(format_time "$TARGET_ELAPSED") exit code: $EXIT_CODE)"
            fi
            
            # Show full log path and error excerpt
            log_error "  Full log: /tmp/buildx-target-$TARGET.log"
            if grep -q "ERROR\|error:" "$TARGET_LOG" 2>/dev/null; then
                log_error "  Error summary:"
                grep -E "(ERROR|error:|FAILED)" "$TARGET_LOG" 2>/dev/null | head -2 | sed 's/^/    /'
            fi
            
            FAILED=$((FAILED+1))
            FAILED_TARGETS+=("$TARGET")
        fi
        echo ""
    done
    
    log_info "Layer $LAYER_NUM: $SUCCESS/$CURRENT_TARGET_NUM targets completed"
    echo ""
    LAYER_NUM=$((LAYER_NUM+1))
done

# Cleanup — only remove the builder we explicitly created above.
# Skip the system-wide image prune; the local cache directory is what matters.
log_info "Cleaning up buildx builder $BUILDER_NAME..."
docker buildx rm "$BUILDER_NAME" 2>/dev/null || true
if [[ "${DOCKERIZED_PRUNE:-0}" == "1" ]]; then
    docker system prune -f -a 2>/dev/null || true
fi

# Keep only failed targets' logs; successful ones carry nothing to investigate.
prune_success_logs /tmp "${SUCCEEDED_TARGETS[@]}"

# Surface aptly-sync failure in the final summary too
if [[ "$APTLY_SYNC_OK" == "0" ]]; then
    log_warning "Remote aptly sync FAILED earlier in this run — built packages may be stale."
fi

# Final Summary
echo ""
echo "========================================="
log_info "BUILD COMPLETE"
# Summary - save to file and print
SUMMARY_FILE="/tmp/buildx-summary-$(date +%s).txt"
{
    echo "========================================="
    echo "Build Summary"
    echo "========================================="
    echo "Successful: $SUCCESS/$TOTAL_TARGETS"
    echo "Failed: $FAILED/$TOTAL_TARGETS"
    echo "Skipped: $SKIPPED/$TOTAL_TARGETS"
    echo "  of which unbound mailstrix:testing ref: $UNBOUND_SKIPPED"
    BUILD_ELAPSED=$(($(date +%s) - BUILD_START_TIME))
    echo "Total Time: $(format_time $BUILD_ELAPSED)"
    echo ""
    
    if [ $((SUCCESS + SKIPPED)) -eq $TOTAL_TARGETS ]; then
        echo "✓ All targets built successfully (or skipped as unchanged)!"
    else
        echo ""
        echo "========================================="
        echo "FAILED TARGETS SUMMARY ($FAILED failures)"
        echo "========================================="
        for i in "${!FAILED_TARGETS[@]}"; do
            target="${FAILED_TARGETS[$i]}"
            echo ""
            echo "[$((i+1))/$FAILED] $target"
            
            # Show error details from log
            TARGET_LOG="/tmp/buildx-target-$target.log"
            if [ -f "$TARGET_LOG" ]; then
                if grep -q '^TIMEOUT: build exceeded ' "$TARGET_LOG"; then
                    echo "  └─ Reason: Build timeout (limit $BUILD_TIMEOUT)"
                elif grep -Eiq 'permission denied while trying to connect to the [Dd]ocker (daemon )?(API|socket)|dial unix /[^ ]*docker.sock: connect: permission denied' "$TARGET_LOG" 2>/dev/null; then
                    echo "  └─ Reason: Permission denied (Docker daemon access)"
                    elif grep -q "ERROR\|error:" "$TARGET_LOG" 2>/dev/null; then
                    echo "  └─ Error details:"
                    grep -E "(ERROR|error:|FAILED)" "$TARGET_LOG" 2>/dev/null | head -2 | sed 's/^/     /'
                else
                    echo "  └─ See full log: $TARGET_LOG"
                fi
            fi
        done
        echo ""
        echo "========================================="
        echo "To investigate failures, run:"
        echo "  tail -100 /tmp/buildx-target-<target-name>.log"
        echo "========================================="
    fi
} | tee "$SUMMARY_FILE"

echo ""
BUILD_ELAPSED=$(($(date +%s) - BUILD_START_TIME))
echo "========================================="
echo -e "  ${GREEN}Successful${NC}: $SUCCESS/$TOTAL_TARGETS"
echo -e "  ${RED}Failed${NC}: $FAILED/$TOTAL_TARGETS"
echo -e "  ${YELLOW}Skipped${NC}: $SKIPPED/$TOTAL_TARGETS"
echo -e "    ${YELLOW}of which unbound mailstrix:testing ref${NC}: $UNBOUND_SKIPPED"
echo -e "  ${BLUE}Total Time${NC}: $(format_time $BUILD_ELAPSED)"
echo ""

if [ $((SUCCESS + SKIPPED)) -eq $TOTAL_TARGETS ]; then
    log_info "✓ All targets built successfully (or skipped as unchanged)!"
else
    echo ""
    echo "========================================="
    log_warning "FAILED TARGETS SUMMARY ($FAILED failures)"
    echo "========================================="
    for i in "${!FAILED_TARGETS[@]}"; do
        target="${FAILED_TARGETS[$i]}"
        echo ""
        echo -e "${RED}[$((i+1))/$FAILED]${NC} $target"
        
        # Show error details from log
        TARGET_LOG="/tmp/buildx-target-$target.log"
        if [ -f "$TARGET_LOG" ]; then
            if grep -q '^TIMEOUT: build exceeded ' "$TARGET_LOG"; then
                echo "  └─ Reason: Build timeout (limit $BUILD_TIMEOUT)"
            elif grep -Eiq 'permission denied while trying to connect to the [Dd]ocker (daemon )?(API|socket)|dial unix /[^ ]*docker.sock: connect: permission denied' "$TARGET_LOG" 2>/dev/null; then
                echo "  └─ Reason: Permission denied (Docker daemon access)"
                elif grep -q "ERROR\|error:" "$TARGET_LOG" 2>/dev/null; then
                echo "  └─ Error details:"
                grep -E "(ERROR|error:|FAILED)" "$TARGET_LOG" 2>/dev/null | head -2 | sed 's/^/     /'
            else
                echo "  └─ See full log: $TARGET_LOG"
            fi
        fi
    done
    echo ""
    echo "========================================="
    echo -e "To investigate failures, run:"
    echo "  tail -100 /tmp/buildx-target-<target-name>.log"
    echo "========================================="
    echo ""
fi

echo ""
log_info "Summary saved to: $SUMMARY_FILE"
echo ""

if [ $FAILED -gt 0 ]; then
    exit 1
fi
