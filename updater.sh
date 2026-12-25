#!/usr/bin/env bash
# updater.sh — Safe updater for physicar-ros
#
# --boot (physicar.sh, before the first launch): checkout and build of the newest
# version tag, so a networked boot comes up already on the latest version.
# In the background (physicar.sh, after the launch): only looks for a newer tag —
# the next boot applies it — and, after the start and then once a day, upgrades the
# physicar pip package.
#
# Safety guarantees:
#   - checkout -f: an update overwrites local edits in the checkout (DEV=true in
#     userdata/.env stops updates); git diff --quiet only confirms the checkout
#   - exec re-launch: re-exec self after update to avoid running stale script
#   - gc.auto=0: prevents git gc (interrupted gc = repo corruption risk)
#   - timeout 30s: prevents hanging on bad network / DNS / no internet
#   - Stale lock cleanup: auto-recover from power loss during git ops
#   - Disk space check: skip update if disk is critically low
#   - fetch with core.fsync=all; a failed fetch removes empty loose objects and
#     refs (what a power cut leaves behind) and is retried once
#   - an update counts as done only once it is BUILT: the marker (below) stays
#     until then, every boot redoes the checkout and the build, and a build
#     that fails returns to the revision the install was built from (the tag
#     is skipped until a newer one appears)
#   - pip install --timeout: prevent pip from hanging forever

set -u

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
REPO_DIR="$SCRIPT_DIR"
WORKSPACE_DIR="$(cd "$REPO_DIR/../.." && pwd)"  # /opt/physicar
INTERVAL="${PHYSICAR_UPDATE_INTERVAL:-60}"  # default: 1 minute
# "<target tag or rev> <fallback rev>": an update that is not built yet. On the
# disk, not in /tmp (emptied at boot): it must outlive a power cut.
PENDING_UPDATE_FILE="$WORKSPACE_DIR/.physicar-update-pending"
# "<tag> <rev>" whose build failed here — not tried again until a newer tag
SKIP_FILE="$WORKSPACE_DIR/.physicar-update-skip"
PENDING_BUILD_FILE="/tmp/.physicar-build-pending"
BUILD_LOCK_FILE="/tmp/.physicar-build.lock"
REPO_REMOTE="https://github.com/physicar-ai/physicar-ros.git"
MIN_DISK_MB=200  # minimum free disk space to proceed with update

log() { echo "[updater] $(date '+%H:%M:%S') $*"; }

# ── detect_tag_pattern ───────────────────────────────────
# Auto-detect major version from current tag (e.g. v1.4.2 → v1.*)
detect_tag_pattern() {
    local tag major
    tag=$(git -C "$REPO_DIR" describe --tags --abbrev=0 HEAD 2>/dev/null)
    if [[ -n "$tag" ]]; then
        major=$(echo "$tag" | grep -oP '^v\d+' 2>/dev/null)
        if [[ -n "$major" ]]; then
            echo "${major}.*"
            return 0
        fi
    fi
    echo "v*"
    return 1
}

# ── resolve_git_dir ──────────────────────────────────────
resolve_git_dir() {
    git -C "$REPO_DIR" rev-parse --absolute-git-dir 2>/dev/null || \
    (cd "$REPO_DIR" && cd "$(git rev-parse --git-dir)" && pwd)
}

# ── clean_stale_locks ────────────────────────────────────
# Remove lock files left by an interrupted git command (power loss / kill -9).
# No git process running = no lock can be in use: every lock under .git goes,
# whatever its age (a Pi without a clock battery starts in the past, so an old
# lock can look minutes "younger" than now, or come from the future). While a
# git process runs (a terminal, code-server's Git extension), only a lock
# older than 5 minutes is taken as stale.
clean_stale_locks() {
    local git_dir="$1" lockfile age
    if ! pgrep -x git >/dev/null 2>&1; then
        while IFS= read -r lockfile; do
            rm -f -- "$lockfile"
            log "removed lock ${lockfile#"$git_dir"/} left by an interrupted git command"
        done < <(find "$git_dir" -name '*.lock' -type f 2>/dev/null)
        return 0
    fi
    for lockfile in "$git_dir/index.lock" "$git_dir/HEAD.lock"; do
        if [[ -f "$lockfile" ]]; then
            age=$(( $(date +%s) - $(stat -c %Y "$lockfile" 2>/dev/null || echo 0) ))
            if (( age > 300 )); then
                rm -f "$lockfile"
                log "removed stale lock $(basename "$lockfile") (age=${age}s)"
            else
                log "lock file exists (age=${age}s) while git runs, skipping"
                return 1
            fi
        fi
    done
    return 0
}

# ── check_disk_space ─────────────────────────────────────
check_disk_space() {
    local avail_mb
    avail_mb=$(df -BM --output=avail "$REPO_DIR" 2>/dev/null | tail -1 | tr -d ' M')
    if [[ -n "$avail_mb" ]] && (( avail_mb < MIN_DISK_MB )); then
        log "disk space critically low: ${avail_mb}MB < ${MIN_DISK_MB}MB, skipping"
        return 1
    fi
    return 0
}

# ── clock_from_web ───────────────────────────────────────
# A Pi has no clock battery: after a long pause it starts in the past, and then
# every web certificate is "not yet valid". chrony puts that right, but some
# networks block the time servers. Until chrony is in step, take the date from
# a web server's answer (asked without the certificate check, which a wrong
# clock fails) when it is more than a minute off. A simulator has no chrony:
# nothing happens there. Returns 0 when the clock was set.
clock_from_web() {
    chronyc -n tracking 2>/dev/null | grep -q 'Not synchronised' || return 1
    local url date=""
    for url in https://github.com https://api.physicar.ai; do
        date=$(curl -skI --max-time 5 "$url" | tr -d '\r' | sed -n 's/^date: //Ip')
        [[ -n "$date" ]] && date=$(date -d "$date" +%s 2>/dev/null) && break
    done
    [[ "$date" =~ ^[0-9]+$ ]] || return 1
    (( date - $(date +%s) > 60 || $(date +%s) - date > 60 )) || return 1
    sudo -n date -s "@$date" >/dev/null 2>&1 || return 1
    log "no time server answers yet: clock set by the answer of $url"
}

# ── fetch_tags ───────────────────────────────────────────
# git fsyncs pack files only by default: a power cut in the seconds after a
# fetch can leave empty loose objects or refs, and every later fetch fails on
# them. Fetch with core.fsync=all; when a fetch fails, remove empty loose
# objects and empty ref files (never valid) and try once more.
# usage: fetch_tags <timeout> [more fetch args]
fetch_tags() {
    local t="$1" err; shift
    err=$(timeout "$t" git -c gc.auto=0 -c core.fsync=all -C "$REPO_DIR" fetch --tags "$@" 2>&1 >/dev/null) && return 0
    # GitHub answers, but its certificate is refused: a wrong clock. Set it and fetch again.
    if [[ "$err" == *certificate* ]] && clock_from_web; then
        timeout "$t" git -c gc.auto=0 -c core.fsync=all -C "$REPO_DIR" fetch --tags "$@" 2>/dev/null && return 0
    fi
    local git_dir empties
    git_dir=$(resolve_git_dir) || return 1
    empties=$(find "$git_dir/objects" -path "$git_dir/objects/[0-9a-f][0-9a-f]/*" -type f -empty 2>/dev/null; \
              find "$git_dir/refs" -type f -empty 2>/dev/null)
    [[ -n "$empties" ]] || return 1
    log "fetch failed; removing $(wc -l <<< "$empties") empty file(s) under .git/objects and .git/refs, retrying"
    while IFS= read -r f; do rm -f -- "$f"; done <<< "$empties"
    timeout "$t" git -c gc.auto=0 -c core.fsync=all -C "$REPO_DIR" fetch --tags "$@" 2>/dev/null
}

# ── reinit_repo ──────────────────────────────────────────
# .git directory missing but source files may exist.
# Re-create git tracking without touching working tree.
reinit_repo() {
    log "reinitializing git in existing directory..."
    git -C "$REPO_DIR" init -b main >/dev/null 2>&1 || { log "git init failed"; return 1; }
    git -C "$REPO_DIR" remote add origin "$REPO_REMOTE" 2>/dev/null || \
        git -C "$REPO_DIR" remote set-url origin "$REPO_REMOTE" 2>/dev/null
    if ! timeout 60 git -C "$REPO_DIR" fetch origin 2>/dev/null; then
        log "fetch failed during reinit"
        return 1
    fi
    git -C "$REPO_DIR" update-ref refs/heads/main refs/remotes/origin/main 2>/dev/null
    git -C "$REPO_DIR" reset HEAD >/dev/null 2>&1
    if git -C "$REPO_DIR" rev-parse HEAD >/dev/null 2>&1; then
        log "reinit successful (working tree preserved)"
        return 0
    fi
    log "reinit failed"
    return 1
}

# ── repair_repo ──────────────────────────────────────────
# Lightweight git repair: remove empty objects and re-fetch.
# Preserves working tree (student modifications).
repair_repo() {
    log "attempting lightweight repo repair..."

    # Remove empty/corrupt object files
    local empty_count
    empty_count=$(find "$REPO_DIR/.git/objects" -type f -empty 2>/dev/null | wc -l)
    if [[ "$empty_count" -gt 0 ]]; then
        log "removing $empty_count empty object files"
        find "$REPO_DIR/.git/objects" -type f -empty -delete
    fi

    # Re-fetch all objects from remote
    if ! timeout 60 git -C "$REPO_DIR" fetch origin 2>/dev/null; then
        log "fetch failed during repair"
        return 1
    fi

    # Restore HEAD → origin/main (keep working tree intact)
    local default_branch
    default_branch=$(git -C "$REPO_DIR" symbolic-ref refs/remotes/origin/HEAD 2>/dev/null | sed 's|refs/remotes/origin/||')
    default_branch="${default_branch:-main}"
    git -C "$REPO_DIR" symbolic-ref HEAD "refs/heads/$default_branch" 2>/dev/null
    git -C "$REPO_DIR" update-ref "refs/heads/$default_branch" "refs/remotes/origin/$default_branch" 2>/dev/null
    git -C "$REPO_DIR" reset HEAD >/dev/null 2>&1

    # Verify repair succeeded
    if git -C "$REPO_DIR" rev-parse HEAD >/dev/null 2>&1; then
        log "lightweight repair successful (working tree preserved)"
        return 0
    fi
    log "lightweight repair failed"
    return 1
}

# ── check_repo_health ───────────────────────────────────
# Detect git repo corruption and repair it without touching the working tree.
check_repo_health() {
    if ! git -C "$REPO_DIR" rev-parse --git-dir >/dev/null 2>&1; then
        log "not a valid git repo (.git missing), attempting reinit..."
        reinit_repo
        return $?
    fi

    # Quick corruption check: verify HEAD is resolvable
    if ! git -C "$REPO_DIR" rev-parse HEAD >/dev/null 2>&1; then
        log "HEAD corrupt, attempting repair..."
        repair_repo
        return $?
    fi
    return 0
}

# ── built_rev ────────────────────────────────────────────
# The revision the current install was built from (its stamp), if it is a
# commit of this repo; else HEAD. That is where a failed update returns to.
built_rev() {
    local rev
    rev=$(cat "$WORKSPACE_DIR/install/.physicar-head" 2>/dev/null)
    if [[ -n "$rev" ]] && git -C "$REPO_DIR" cat-file -e "$rev^{commit}" 2>/dev/null; then
        echo "$rev"
    else
        git -C "$REPO_DIR" rev-parse HEAD 2>/dev/null
    fi
}

# ── checkout_files ───────────────────────────────────────
# git checkout -f that writes only the files that differ. The boot script runs
# chown -R over the workspace, which gives every file a new ctime: git takes
# them all for changed, writes them all, and make then compiles every package
# again. Refreshing the index first makes git compare the contents instead (so
# a file that a power cut left empty or full of zeros is still written again).
checkout_files() {
    git -c gc.auto=0 -c core.fsync=all -C "$REPO_DIR" update-index -q --refresh >/dev/null 2>&1
    git -c gc.auto=0 -c core.fsync=all -c advice.detachedHead=false -C "$REPO_DIR" checkout -f "$1" 2>/dev/null
}

# ── force_checkout ───────────────────────────────────────
# Checkout a tag (or rev) and verify file consistency.
# Writes the pending marker "<tag> <fallback>" before the checkout; it stays
# until the update is built (boot mode below). Returns 0 on success.
force_checkout() {
    local tag="$1" fallback="${2:--}"
    local target_rev
    target_rev=$(git -C "$REPO_DIR" rev-parse "$tag^{}" 2>/dev/null) || return 1
    # this run's update, also when the marker cannot be written or read back
    UPD_TARGET="$tag"; UPD_FALLBACK="$fallback"

    # Mark intent before checkout (survives power loss)
    echo "$tag $fallback" > "$PENDING_UPDATE_FILE"
    sync  # flush to disk

    if ! checkout_files "$tag"; then
        log "checkout -f failed for $tag"
        return 1
    fi
    sync  # the new files, before anything is built from them

    # Verify: HEAD must match target
    local head_rev
    head_rev=$(git -C "$REPO_DIR" rev-parse HEAD 2>/dev/null)
    if [[ "$head_rev" != "$target_rev" ]]; then
        log "checkout verification failed: HEAD=$head_rev expected=$target_rev"
        return 1
    fi

    # Verify: working tree must be clean against the tag
    if ! git -C "$REPO_DIR" diff --quiet "$tag" 2>/dev/null; then
        log "checkout incomplete: working tree differs from $tag"
        return 1
    fi

    log "checkout $tag verified OK"
    return 0
}

# ── resume_pending_update ────────────────────────────────
# If a previous checkout was interrupted (power loss during
# checkout -f), the pending marker file still exists.
# Resume by re-doing the checkout.
resume_pending_update() {
    [[ -f "$PENDING_UPDATE_FILE" ]] || return 1
    local pending_tag fallback
    read -r pending_tag fallback < "$PENDING_UPDATE_FILE" 2>/dev/null
    if [[ -z "$pending_tag" ]]; then
        rm -f "$PENDING_UPDATE_FILE"
        return 1
    fi
    log "resuming interrupted update to $pending_tag"

    # Ensure repo is healthy first
    check_repo_health || return 1

    # Re-fetch in case the interrupted fetch left incomplete objects
    fetch_tags "${FETCH_TIMEOUT:-30}"

    # Verify tag still exists
    if ! git -C "$REPO_DIR" rev-parse "$pending_tag^{}" >/dev/null 2>&1; then
        log "pending tag $pending_tag no longer exists, clearing"
        rm -f "$PENDING_UPDATE_FILE"
        return 1
    fi

    # Again even if HEAD is there already: a power cut right after the
    # checkout can leave files empty that git still counts as checked out.
    if force_checkout "$pending_tag" "${fallback:--}"; then
        return 0
    fi
    log "resume failed for $pending_tag"
    # the marker stays unless the tree is back on the built revision: the next
    # boot tries again instead of running from a half-written tree
    if return_to_fallback "${fallback:--}"; then
        rm -f "$PENDING_UPDATE_FILE"
    fi
    return 1
}

# ── return_to_fallback ───────────────────────────────────
# After a checkout that failed half-way: put the tree back to the revision the
# install was built from.
return_to_fallback() {
    local rev="$1"
    [[ -n "$rev" && "$rev" != "-" ]] || return 1
    checkout_files "$rev" || return 1
    sync
}

# ── safe_update ──────────────────────────────────────────
# Returns 0 if updated, 1 otherwise.
safe_update() {
    # 0) Resume interrupted checkout from previous run
    if resume_pending_update; then
        return 0
    fi

    # 1) Health check (detect corruption)
    check_repo_health || return 1

    # 2) Resolve git dir and clean stale locks
    local git_dir
    git_dir=$(resolve_git_dir) || return 1
    clean_stale_locks "$git_dir" || return 1

    # 3) Disk space check
    check_disk_space || return 1

    # 4) Fetch tags with timeout (network failure = skip)
    if ! fetch_tags "${FETCH_TIMEOUT:-30}"; then
        log "fetch failed (network unavailable?)"
        return 1
    fi

    # 5) Find latest matching tag
    local tag_pattern
    tag_pattern="$(detect_tag_pattern)"
    local latest
    latest=$(git -C "$REPO_DIR" tag -l "$tag_pattern" --sort=-v:refname | head -1)
    if [[ -z "$latest" ]]; then
        return 1
    fi

    # 6) Check if update is needed
    local current_rev target_rev
    current_rev=$(git -C "$REPO_DIR" rev-parse HEAD 2>/dev/null)
    target_rev=$(git -C "$REPO_DIR" rev-parse "$latest^{}" 2>/dev/null)
    if [[ "$current_rev" == "$target_rev" ]]; then
        return 1  # up to date
    fi

    # 7) Don't roll back if HEAD is ahead of latest tag
    if git -C "$REPO_DIR" merge-base --is-ancestor "$target_rev" "$current_rev" 2>/dev/null; then
        return 1  # HEAD is ahead of latest tag
    fi

    # 7b) A tag whose build failed on this machine is not tried again
    if [[ "$(cat "$SKIP_FILE" 2>/dev/null)" == "$latest $target_rev" ]]; then
        return 1
    fi

    # 8) Checkout with verification (force — overwrite local changes)
    local current_tag fallback
    current_tag=$(git -C "$REPO_DIR" describe --tags --exact-match HEAD 2>/dev/null || echo "${current_rev:0:8}")
    fallback=$(built_rev)
    log "updating: $current_tag → $latest"
    if ! force_checkout "$latest" "${fallback:--}"; then
        log "update to $latest failed"
        if return_to_fallback "${fallback:--}"; then
            rm -f "$PENDING_UPDATE_FILE"
        fi
        return 1
    fi
    log "updated to $latest"
    return 0
}

# ── safe_build ───────────────────────────────────────────
# Build with symlink-install. Backs up install/ so a failed or
# interrupted build can be rolled back on next boot.
# Serialized against the boot script's self-heal rebuild via BUILD_LOCK_FILE —
# two concurrent colcon builds in one workspace corrupt each other.
# Returns 0 built, 1 the build failed, 2 refused for disk space before
# anything was touched.
safe_build() {
    ( flock -x 200; safe_build_locked ) 200>"$BUILD_LOCK_FILE"
}

# The same from an empty build/ (what the boot script's "Retrying clean" does):
# some failures come from the previous revision's build files, not the source.
safe_build_clean() {
    ( flock -x 200; rm -rf "$WORKSPACE_DIR/build"; safe_build_locked ) 200>"$BUILD_LOCK_FILE"
}

safe_build_locked() {
    local install_dir="$WORKSPACE_DIR/install"
    local backup_dir="$WORKSPACE_DIR/install.bak"

    check_disk_space || return 2

    # Mark build in progress
    echo "$(date +%s)" > "$PENDING_BUILD_FILE"
    sync
    # Programs newer than "now": the clock is behind, make would take the new sources for old ones.
    [[ -z "$(find "$WORKSPACE_DIR/build" -maxdepth 2 -newer "$PENDING_BUILD_FILE" -print -quit 2>/dev/null)" ]] || rm -rf "$WORKSPACE_DIR/build"

    # Backup current install (atomic rename)
    if [[ -d "$install_dir" ]]; then
        rm -rf "$backup_dir" 2>/dev/null
        mv "$install_dir" "$backup_dir"
    fi

    log "building (symlink-install)..."
    # setup.bash reads unset variables (AMENT_TRACE_SETUP_FILES), so it must be
    # sourced with -u off; pipefail makes the if see colcon's status, not tail's.
    if (set -o pipefail && cd "$WORKSPACE_DIR" && \
        { set +u; source /opt/ros/lyrical/setup.bash; set -u; } && \
        colcon build --symlink-install \
            --base-paths src/physicar-ros \
            --cmake-args -DCMAKE_BUILD_TYPE=Release 2>&1 | tail -5); then
        # Build succeeded — remove backup and pending marker, and stamp
        # the revision this install was built from (boot self-heal checks it).
        # sync first: the stamp must not reach the disk before the build does.
        sync
        git -C "$REPO_DIR" rev-parse HEAD > "$install_dir/.physicar-head" 2>/dev/null || true
        sync
        rm -rf "$backup_dir" 2>/dev/null
        rm -f "$PENDING_BUILD_FILE"
        log "build successful"
        return 0
    else
        # Build failed — restore backup
        log "build FAILED, restoring previous install"
        rm -rf "$install_dir" 2>/dev/null
        if [[ -d "$backup_dir" ]]; then
            mv "$backup_dir" "$install_dir"
        fi
        rm -f "$PENDING_BUILD_FILE"
        return 1
    fi
}

# ── recover_install ──────────────────────────────────────
# Called at startup: if a build was interrupted (power loss),
# restore install/ from backup.
recover_install() {
    local install_dir="$WORKSPACE_DIR/install"
    local backup_dir="$WORKSPACE_DIR/install.bak"

    if [[ -f "$PENDING_BUILD_FILE" ]] || [[ -d "$backup_dir" ]]; then
        log "detected interrupted build, recovering..."
        rm -rf "$install_dir" 2>/dev/null
        if [[ -d "$backup_dir" ]]; then
            mv "$backup_dir" "$install_dir"
            log "restored install from backup"
        fi
        rm -f "$PENDING_BUILD_FILE"
    fi
}

# ── safe_pip_upgrade ─────────────────────────────────────
safe_pip_upgrade() {
    check_disk_space || return 1
    # only an upgrade is worth a line in the log
    timeout 60 pip3 install --upgrade --timeout 15 physicar 2>/dev/null | grep '^Successfully installed' || true
}

# ── fetch_editor ─────────────────────────────────────────
# A new code-server for a robot (deploy/code-server-pin): over 200 MB, 600 unpacked.
# So it comes while the robot runs, goes on where it stopped, and then lies ready as
# /usr/local/lib/code-server-<version>. The next boot patches it and switches to it
# (converge_codeserver_version in physicar.sh).
# "slowly": the camera pictures share the Wi-Fi with it, the student's files the card.
editor_pin() { tr -d '[:space:]' < "$REPO_DIR/deploy/code-server-pin" 2>/dev/null; }
fetch_editor() { # [slowly]
    local pin dir file rc web=() card=()
    pin=$(editor_pin)
    dir="/usr/local/lib/code-server-$pin"
    file="$WORKSPACE_DIR/.physicar-editor-$pin.tar.gz"
    [[ -n "$pin" && ! -d "$dir" ]] || return 0
    if [[ "${1:-}" == slowly ]]; then
        web=(--limit-rate 1M)
        card=(--checkpoint=1000 --checkpoint-action=sleep=1)   # a second's rest every 10 MB
    fi
    (( $(df -BM --output=avail "$WORKSPACE_DIR" | tail -1 | tr -d ' M') > 1500 )) || return 1
    curl -fsSL -C - "${web[@]}" --connect-timeout 15 --speed-limit 1000 --speed-time 60 -o "$file" \
        "https://github.com/coder/code-server/releases/download/v$pin/code-server-$pin-linux-$(dpkg --print-architecture).tar.gz" 2>/dev/null
    rc=$?
    if (( rc == 0 )); then
        sudo -n rm -rf "$dir.new"
        sudo -n mkdir "$dir.new"
        if sudo -n nice -n 19 tar "${card[@]}" -C "$dir.new" --strip-components=1 -xzf "$file" 2>/dev/null \
           && [[ "$("$dir.new/bin/code-server" --version 2>/dev/null | grep -oEm1 '^[0-9]+\.[0-9]+\.[0-9]+')" == "$pin" ]]; then
            sync   # all of it is on the card before it gets the name that counts
            sudo -n mv "$dir.new" "$dir"
            rm -f "$file"
            log "code-server $pin is here — the next boot switches to it"
            return 0
        fi
        sudo -n rm -rf "$dir.new"
    fi
    # Damaged, or the server has nothing to go on with (22, 33): from the start again.
    # Everything else is a line that broke: the next round goes on from there.
    case $rc in 0|22|33) rm -f "$file" ;; esac
    return 1
}

# ── re-exec guard ────────────────────────────────────────
# After checkout, updater.sh itself may have changed.
# Re-exec to run the new version instead of continuing with stale code.
maybe_reexec() {
    local new_hash old_hash
    new_hash=$(md5sum "$SCRIPT_DIR/updater.sh" 2>/dev/null | cut -d' ' -f1)
    old_hash="${_UPDATER_SELF_HASH:-}"
    if [[ -n "$old_hash" && "$new_hash" != "$old_hash" ]]; then
        log "updater.sh changed, re-executing..."
        export _UPDATER_SELF_HASH="$new_hash"
        exec bash "$SCRIPT_DIR/updater.sh" "$@"
    fi
    export _UPDATER_SELF_HASH="$new_hash"
}

# ── Boot mode (--boot) ───────────────────────────────────
# One-shot update that physicar.sh calls synchronously right before launch: with internet,
# update to the latest so the first run comes up on the new version (same UX as the physicar-ext auto-update).
# Offline: proceed with the existing code after a short fetch timeout (10s).
# maybe_reexec omitted — new updater code taking effect from the next boot is enough.
#
# The update is done once it is BUILT. A build that fails (a tag that does not
# compile here, a missing package) returns to the revision the install was
# built from and rebuilds that, so the robot keeps working; the tag is skipped
# until a newer one appears. A power cut at any point leaves the marker, and
# the next boot carries on from it.
#
# A failed build is tried once more from an empty build/ before the tag is
# counted as failed. A build refused for lack of disk space is not the tag's
# fault: the tree goes back to the built revision and a later boot tries
# again; so does a build that failed while the disk is (now) under the limit.
boot_update() {
    local target fallback rc
    UPD_TARGET=""; UPD_FALLBACK=""
    if ! safe_update; then
        return 0   # no update (offline, up to date, skipped, or it failed before the checkout)
    fi
    target="${UPD_TARGET:-?}"; fallback="${UPD_FALLBACK:--}"
    safe_build; rc=$?
    if (( rc == 1 )) && [[ "$fallback" != "-" ]]; then
        log "build of $target failed — trying once more from an empty build/"
        safe_build_clean; rc=$?
    fi
    if (( rc == 0 )); then
        rm -f "$PENDING_UPDATE_FILE"
        [[ "$fallback" == "-" ]] || rm -f "$SKIP_FILE"   # a new tag built: forget the skipped one
        sync
        return 0
    fi
    if [[ "$fallback" == "-" ]]; then
        # building the fallback itself (resumed): the boot script's own rebuild takes over, as before
        log "build of $target FAILED and there is no revision to return to"
        rm -f "$PENDING_UPDATE_FILE"
        return 1
    fi
    if (( rc == 2 )) && [[ -d "$WORKSPACE_DIR/build" ]]; then
        # refused before anything was touched: install/ and build/ are the
        # built revision's, so going back needs no build
        log "no disk space to build $target — staying on ${fallback:0:8}, a later boot tries again"
        if return_to_fallback "$fallback"; then
            rm -f "$PENDING_UPDATE_FILE"
        fi
        return 1
    fi
    if (( rc == 1 )) && check_disk_space; then
        log "build of $target FAILED — returning to ${fallback:0:8}; $target is skipped until a newer tag"
        echo "$target $(git -C "$REPO_DIR" rev-parse "$target^{}" 2>/dev/null)" > "$SKIP_FILE"
    else
        log "build of $target failed with the disk under the limit — returning to ${fallback:0:8}, a later boot tries again"
    fi
    # the marker names the fallback before its checkout starts, so an
    # interrupted or impossible checkout never leaves the failed tag in it
    echo "$fallback -" > "$PENDING_UPDATE_FILE"
    sync
    if force_checkout "$fallback" "-" && safe_build; then
        rm -f "$PENDING_UPDATE_FILE"
        sync
        log "back on ${fallback:0:8}"
        return 0
    fi
    # The marker ("<fallback> -") stays: the next boot builds the fallback once
    # more, then leaves it to the boot script's own rebuild.
    log "rebuild of ${fallback:0:8} failed too"
    return 1
}

if [[ "${1:-}" == "--boot" ]]; then
    if [[ "${DEV:-}" != "true" ]]; then
        log "boot update check..."
        # A build that a power cut ended: the programs it linked last may be empty (their data was not
        # on the card yet) and make would take them for finished. The next build starts from nothing.
        [[ ! -d "$WORKSPACE_DIR/install.bak" ]] || rm -rf "$WORKSPACE_DIR/build"
        recover_install
        # locks a power cut left during a checkout would stop the resume below
        _git_dir=$(resolve_git_dir) && clean_stale_locks "$_git_dir"
        FETCH_TIMEOUT=10
        boot_update
    fi
    exit 0
fi

# ── Code-server alone (--editor) ─────────────────────────
# physicar.sh calls it on a robot that has none that runs.
if [[ "${1:-}" == "--editor" ]]; then
    fetch_editor
    exit
fi

# ── update_available ─────────────────────────────────────
# Fetch tags and report whether a newer one exists — WITHOUT touching the
# working tree. The live tree is only ever moved at boot (--boot).
update_available() {
    check_disk_space || return 1     # a fetch still downloads objects
    check_repo_health || return 1
    local pattern latest cur
    pattern=$(detect_tag_pattern)
    fetch_tags 30 --force || return 1
    ONLINE=1
    latest=$(git -C "$REPO_DIR" tag -l "$pattern" --sort=-version:refname | head -1)
    [[ -n "$latest" ]] || return 1
    cur=$(git -C "$REPO_DIR" rev-parse HEAD 2>/dev/null)
    [[ "$(git -C "$REPO_DIR" rev-parse "$latest^{}" 2>/dev/null)" != "$cur" ]]
}

# ── Main loop ────────────────────────────────────────────
maybe_reexec "$@"

log "started (interval=${INTERVAL}s)"

# Recover from interrupted build (power loss during colcon build)
recover_install

# Initial delay: let build + launch stabilize first
sleep 120
ONLINE=""; PIP_NEXT=0

while true; do
    # Re-source .env every iteration — DEV=true added mid-run must take effect
    # without a reboot (env inherited at boot would otherwise stay stale), and
    # so must a line that was taken out.
    unset DEV
    ENV_FILE="$WORKSPACE_DIR/userdata/.env"
    if [ -f "$ENV_FILE" ] && bash -n "$ENV_FILE" 2>/dev/null; then
        set -a; . "$ENV_FILE"; set +a
    fi
    INTERVAL="${PHYSICAR_UPDATE_INTERVAL:-60}"

    # Skip ALL updates in DEV mode
    if [[ "${DEV:-}" == "true" ]]; then
        sleep "$INTERVAL"
        continue
    fi

    # Fetch/notify ONLY — never checkout into the LIVE tree. A running
    # webserver hot-reloads swapped sources immediately and imports of
    # not-yet-built modules crash it, and safe_build parks install/ in
    # install.bak for the whole build (real incident 2026-09-05: cloud sims
    # crash-looped on "cannot import name 'racing'"). The checkout+build
    # pair runs synchronously at boot (--boot), before anything launches.
    clock_from_web   # also after a network that was joined later than the start
    if update_available; then
        log "update available — applies at next boot"
    fi
    # (a simulator has no such link: its code-server lies elsewhere, deploy/sim/codeserver.sh)
    if [[ -L /usr/local/lib/code-server \
          && ! /usr/local/lib/code-server -ef "/usr/local/lib/code-server-$(editor_pin)" ]]; then
        fetch_editor slowly
    fi

    # once a day is enough for the package (pip costs seconds of a core); the first time with internet
    if [[ -n "$ONLINE" ]] && (( SECONDS >= PIP_NEXT )); then
        safe_pip_upgrade
        PIP_NEXT=$(( SECONDS + 86400 ))
    fi

    sleep "$INTERVAL"
done
