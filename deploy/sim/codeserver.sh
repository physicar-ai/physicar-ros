#!/bin/bash
# code-server convergence for the sim workspace — sourced, not executed.
#   version pin (deploy/code-server-version) · webview mic/cam allow-list · service-worker
#   non-blocking patch · default folder · branding · settings (chat switch)
# Used by entrypoint.sh (every boot, before supervisord) AND by physicar.sh right after the
# boot-time tag update changed the checkout: the entrypoint ran with the OLD pin, so a pin
# raised by a new tag would otherwise only take effect on the following boot (seen 2026-10-14:
# v1.2.3 checked out at boot, code-server still on the old pin until the next restart).
# Every function is idempotent; codeserver_converge_all never fails the caller.
ROS_DIR="${ROS_DIR:-$(cd "$(dirname "${BASH_SOURCE[0]}")/../.." && pwd)}"
CS_UPDATED="${CS_UPDATED:-0}"

# ── code-server settings convergence (idempotent, every boot) ──
# The seed (deploy/*/home/.../User/settings.json) is copied ONCE; a key added to the
# seed later never reaches an existing instance (install-sim.sh pointed at a "boot
# merge" that did not exist). Only one key is converged on purpose — the AI chat
# switch: without it the stock Chat view sits next to PHYSICAR AI in the secondary
# side bar. A missing key is inserted; a key the user set (true or false) is left
# alone. Text insertion after the first "{" keeps comments and formatting intact.
converge_codeserver_settings() {
  local f="$1"
  [ -f "$f" ] && [ ! -L "$f" ] || return 0
  grep -q '"chat.disableAIFeatures"' "$f" && return 0
  python3 - "$f" <<'PYSET' || echo "[settings] WARNING: could not insert chat.disableAIFeatures"
import sys
p = sys.argv[1]
s = open(p, encoding="utf-8").read()
i = s.find("{")
if i < 0: sys.exit(1)
nl = "\n" if "\n" in s[i:i + 3] else ""
s = s[:i + 1] + nl + '  "chat.disableAIFeatures": true,' + (nl or " ") + s[i + 1:].lstrip("\n") if nl else s[:i + 1] + ' "chat.disableAIFeatures": true,' + s[i + 1:]
open(p, "w", encoding="utf-8").write(s)
print("[settings] chat.disableAIFeatures: true added to " + p)
PYSET
}

# ── code-server version convergence (repo pin, idempotent) ──
# deploy/code-server-version is the single source of truth — install that
# version when the installed one differs. Prevents bake pinning: one pin-line
# update brings every instance along on its next boot, no AMI rebake.
# Before raising the pin, download the new release tar and grep that the
# patch patterns below (B/C·folder) and the branding paths still hold.
# Failure/offline/timeout keeps the current version — never block boot
# (retried next boot). supervisord (= code-server) is not running yet at
# this point, so no restart is needed.
# Sets CS_UPDATED=1 when a different version was installed (caller restarts code-server if it is running).
converge_codeserver_version() {
  CS_PIN=$(tr -d '[:space:]' < "$ROS_DIR/deploy/code-server-version" 2>/dev/null || true)
  # The first --version line can be a config-file creation log line — pick only the version line
  CS_CUR=$(code-server --version 2>/dev/null | grep -oEm1 '^[0-9]+\.[0-9]+\.[0-9]+' || true)
  if [ -n "$CS_PIN" ] && [ "$CS_PIN" != "$CS_CUR" ]; then
    echo "[code-server] ${CS_CUR:-none} -> $CS_PIN"
    # pipefail: `curl | sh` otherwise reports sh's status (0 on an empty download). Then verify
    # what is actually installed — only a confirmed switch counts (and triggers a restart).
    if timeout 300 bash -c "set -o pipefail; curl -fsSL https://code-server.dev/install.sh | sudo sh -s -- --version='$CS_PIN'" \
       && [ "$(code-server --version 2>/dev/null | grep -oEm1 '^[0-9]+\.[0-9]+\.[0-9]+' || true)" = "$CS_PIN" ]; then
      echo "[code-server] now $CS_PIN"
      CS_UPDATED=1
      sudo rm -rf /root/.cache/code-server   # the archives the install script keeps (over 200 MB per version)
    else
      echo "[code-server] WARNING: update failed — keeping ${CS_CUR:-none}"
    fi
  fi
}

# ── code-server webview microphone/camera patch (idempotent, every boot) ──
# The install script patches once, but a code-server update restores the
# bundle — re-apply here (no-op when already patched).
patch_codeserver_webview_media() {
  local cs_bin cs_vscode
  cs_bin=$(readlink -f "$(command -v code-server)" 2>/dev/null) || return 0
  cs_vscode=$(dirname "$cs_bin")/../lib/vscode
  [ -d "$cs_vscode/out" ] || cs_vscode=/usr/lib/code-server/lib/vscode
  [ -d "$cs_vscode/out" ] || { echo "[media-patch] vscode bundle not found"; return 0; }

  # Allow-list patterns per code-server generation (each patched idempotently):
  #  A) legacy literal allow string
  #  B) workbench JS — allow list built as a JS array
  #  C) inner webview iframe (pre/index.html) — allowRules array
  # B and C name only the entries that every version has: 4.151 adds
  # local-network-access by itself, for the browsers that know it.
  local A_OLD='clipboard-read; clipboard-write'
  local A_NEW='clipboard-read; clipboard-write; microphone; camera'
  local B_OLD='"cross-origin-isolated","autoplay"'
  local B_NEW='"cross-origin-isolated","autoplay","microphone","camera"'
  local C_OLD="'cross-origin-isolated;', 'autoplay;'"
  local C_NEW="'cross-origin-isolated;', 'autoplay;', 'microphone;', 'camera;'"
  # there already, also from the pattern of an earlier release
  local B_HAS='"microphone","camera"' C_HAS="'microphone;', 'camera;'"

  local n=0 f changed
  while IFS= read -r f; do
    changed=0
    if grep -qF "$A_OLD" "$f" && ! grep -qF "$A_NEW" "$f"; then
      sudo sed -i "s/$A_OLD/$A_NEW/g" "$f" && changed=1
    fi
    if grep -qF "$B_OLD" "$f" && ! grep -qF "$B_HAS" "$f"; then
      sudo sed -i "s/$B_OLD/$B_NEW/g" "$f" && changed=1
    fi
    if grep -qF "$C_OLD" "$f" && ! grep -qF "$C_HAS" "$f"; then
      sudo sed -i "s|$C_OLD|$C_NEW|g" "$f" && changed=1
    fi
    [ "$changed" = "1" ] && n=$((n+1))
  done < <(grep -rlF -e "$A_OLD" -e "$B_OLD" -e "$C_OLD" "$cs_vscode/out" 2>/dev/null)
  echo "[media-patch] patched $n file(s) under $cs_vscode/out"

  # Silent-failure guard: after patching, at least one file must carry one of
  # the patched allow-lists. If none do, a code-server update changed the
  # pattern shape (it happened at 4.12x already) — warn loudly so it shows up
  # in the boot log instead of mic/cam just silently breaking.
  if ! grep -rqF -e "$A_NEW" -e "$B_HAS" -e "$C_HAS" "$cs_vscode/out" 2>/dev/null; then
    echo "[media-patch] WARNING: no known allow-list pattern found in this code-server version — webview mic/cam will stay blocked until the patterns in this function are updated"
  fi

  # CSP hash resync: recent code-server pins the webview index.html inline
  # script with a CSP 'sha256-…'. The moment pattern C edits that script
  # the hash mismatches and the browser blocks it → every webview
  # (extension panels·custom editors) renders blank.
  # → Recompute each patched HTML's inline-script sha256 and fix the CSP (idempotent).
  while IFS= read -r f; do
    sudo python3 - "$f" <<'PYCSP'
import sys, re, hashlib, base64
p = sys.argv[1]
s = open(p, encoding='utf-8').read()
m = re.search(r"<script(?![^>]*\bsrc=)[^>]*>(.*?)</script>", s, re.S)
if not m: sys.exit(0)
h = base64.b64encode(hashlib.sha256(m.group(1).encode()).digest()).decode()
s2, n = re.subn(r"'sha256-[A-Za-z0-9+/=]+'", "'sha256-" + h + "'", s)
if n and s2 != s:
    open(p, 'w', encoding='utf-8').write(s2)
    print('[media-patch] CSP hash resynced: ' + p)
PYCSP
  done < <(grep -rlF "$C_HAS" "$cs_vscode/out" --include='*.html' 2>/dev/null)
}

# ── Webview service-worker patch (idempotent, every boot) ──
# A web page inside the editor (the PhysiCar panel, app.physicar) gets its files
# through VS Code's webview ServiceWorker. Two things in the start of such a
# page (pre/index.html) could keep it blank:
# - It AWAITS an update() of that worker, and Chrome can hold an update job
#   back for ~60s (real devices and cloud sim alike). Not awaiting it is not
#   enough: register() of the next page waits in the same queue. The SW scope
#   embeds the build commit (/stable-<commit>/...), so a code-server update
#   lands on a fresh scope and stale resources are impossible: no check at all.
# - It waits until that worker controls the page and hands the files to "the
#   controller". On a browser's first visit a page can load just before the
#   worker takes over. It then stays with code-server's own worker (scope /),
#   which drops the files, or with none and waits for ever: a blank panel or a
#   spinner that never ends, until the window is loaded again. The files go to
#   the worker of the page's own registration instead. Do not wait for its
#   state "activated": WebKit once told a page "activating" and nothing more.
# The CSP script hash is resynced. A code-server update restores the stock
# file, so re-apply every boot (no-op when already patched).
patch_codeserver_webview_sw() {
  local cs_bin cs_vscode f
  cs_bin=$(readlink -f "$(command -v code-server)" 2>/dev/null) || return 0
  cs_vscode=$(dirname "$cs_bin")/../lib/vscode
  [ -d "$cs_vscode/out" ] || cs_vscode=/usr/lib/code-server/lib/vscode
  f="$cs_vscode/out/vs/workbench/contrib/webview/browser/pre/index.html"
  [ -f "$f" ] || { echo "[sw-patch] pre/index.html not found"; return 0; }
  sudo python3 - "$f" <<'PYSW' || true
import base64, hashlib, re, sys
p = sys.argv[1]
src = open(p, encoding="utf-8").read()
if "ownWorker" in src:
    sys.exit(0)
m = re.search(r'(<script async type="module">)(.*?)(</script>)', src, re.S)
script = m.group(2) if m else ""
# the wait for the worker: the stock lines, or what this patch made of them before
wait = re.compile(r"if \(navigator\.serviceWorker\.controller\) \{(?:(?!return resolve).)*?"
                  r"'controllerchange', r, \{ once: true \}\);\s*\}\);\s*\}\n", re.S)
ready = "const workerReady = new Promise("
send = "assertIsDefined(navigator.serviceWorker.controller).postMessage("
if (len(wait.findall(script)), script.count(ready), script.count(send)) != (1, 1, 3):
    print("[sw-patch] WARNING: known pattern not found in this code-server version — webviews may stay blank on a first visit until this patch is updated")
    sys.exit(0)
script = wait.sub(lambda _: "/* PhysiCar: this page's own worker, whoever controls the page; no update check */\n"
    "\t\t\t\t\townWorker = () => [registration.active, navigator.serviceWorker.controller].find(w => w?.scriptURL.startsWith(registration.scope));\n"
    "\t\t\t\t\twhile (!ownWorker()) { await new Promise(r => setTimeout(r, 20)); }\n", script)
script = script.replace(ready, "let ownWorker;\n\t\t" + ready).replace(send, "assertIsDefined(ownWorker()).postMessage(")
out = src[:m.start(2)] + script + src[m.end(2):]
h = base64.b64encode(hashlib.sha256(script.encode("utf-8")).digest()).decode()
out = re.sub(r"script-src 'sha256-[A-Za-z0-9+/=]+'", "script-src 'sha256-" + h + "'", out, count=1)
open(p, "w", encoding="utf-8", newline="\n").write(out)
print("[sw-patch] webviews hand their files to their own worker")
PYSW
}

# ── code-server default folder patch (idempotent, every boot) ──
# Open a bare / (no query) at the default workspace (/home/physicar/physicar_ws).
# The workbench reads `folder` only from the browser address bar, so a
# server-side redirect (302) dirties the bar with ?folder=…, and briefly
# rewriting the bar races the moment the workbench reads the query →
# planting a "default folder when the query is absent" fallback directly in
# the workspace-provider bundle is the only deterministic option.
# (The nginx internal rewrite suppresses the server 302; this patch supplies
# the client-side default.)
patch_codeserver_default_folder() {
  local cs_bin cs_vscode wb
  cs_bin=$(readlink -f "$(command -v code-server)" 2>/dev/null) || return 0
  cs_vscode=$(dirname "$cs_bin")/../lib/vscode
  [ -d "$cs_vscode/out" ] || cs_vscode=/usr/lib/code-server/lib/vscode
  wb="$cs_vscode/out/vs/code/browser/workbench/workbench.js"
  [ -f "$wb" ] || { echo "[folder-patch] workbench.js not found"; return 0; }
  grep -q 'pc-default-folder' "$wb" && return 0
  sudo python3 - "$wb" <<'PYFOLD'
import sys
p = sys.argv[1]
s = open(p, encoding='utf-8').read()
old = 'new URL(document.location.href).searchParams.forEach'
new = ('(()=>{/*pc-default-folder*/const u=new URL(document.location.href);'
       'u.searchParams.has("folder")||u.searchParams.has("workspace")||u.searchParams.has("ew")||'
       'u.searchParams.set("folder","/home/physicar/physicar_ws");return u})().searchParams.forEach')
n = s.count(old)
if n != 1:
    print('[folder-patch] WARNING: pattern x%d (expected 1) — skipped, default folder inactive' % n)
    sys.exit(0)
open(p, 'w', encoding='utf-8').write(s.replace(old, new))
print('[folder-patch] default folder patched into workbench.js')
PYFOLD
}

# ── Branding re-apply (idempotent, every boot) ──
# Favicon/PWA/titlebar icons live inside the install tree, so a code-server
# update reverts them — re-cover them every boot for the same reason as the
# media patch (same logic as install-sim.sh's branding block; sudo is needed
# here because we run as the physicar user).
brand_codeserver() {
  local static res media om b64 _svg _png
  static="$ROS_DIR/physicar_webserver/static"
  [ -f "$static/favicon.ico" ] || return 0
  res=$(find /usr/lib /usr/local/lib -path '*code-server*/lib/vscode/resources/server' -type d 2>/dev/null | head -1)
  if [ -n "$res" ]; then
    sudo cp "$static/favicon.ico" "$res/favicon.ico"
    sudo cp "$static/img/code-192.png" "$res/code-192.png"
    sudo cp "$static/img/code-512.png" "$res/code-512.png"
  fi
  media=$(find /usr/lib /usr/local/lib -path '*code-server*/src/browser/media' -type d 2>/dev/null | head -1)
  if [ -n "$media" ]; then
    sudo cp "$static/favicon.ico" "$media/favicon.ico"
    b64=$(base64 -w0 "$static/img/code-192.png")
    for _svg in favicon.svg favicon-dark-support.svg; do
      printf '<svg xmlns="http://www.w3.org/2000/svg" width="192" height="192"><image width="192" height="192" href="data:image/png;base64,%s"/></svg>' "$b64" | sudo tee "$media/$_svg" >/dev/null
    done
    for _png in pwa-icon-192.png pwa-icon-maskable-192.png; do
      [ -f "$media/$_png" ] && sudo cp "$static/img/code-192.png" "$media/$_png"
    done
    for _png in pwa-icon-512.png pwa-icon-maskable-512.png; do
      [ -f "$media/$_png" ] && sudo cp "$static/img/code-512.png" "$media/$_png"
    done
  fi
  om=$(find /usr/lib /usr/local/lib -path '*code-server*/lib/vscode/out/media' -type d 2>/dev/null | head -1)
  if [ -n "$om" ] && [ -f "$om/code-icon.svg" ]; then
    b64=$(base64 -w0 "$static/img/code-192.png")
    printf '<svg xmlns="http://www.w3.org/2000/svg" width="192" height="192"><image width="192" height="192" href="data:image/png;base64,%s"/></svg>' "$b64" | sudo tee "$om/code-icon.svg" >/dev/null
  fi
  return 0
}

# ── Python Environments extension: not on this platform ──
# ms-python.python's extension pack brings in ms-python.vscode-python-envs, which checks
# python.defaultInterpreterPath with the native finder (pet) that the "universal" Python
# build we get on arm64 does not carry — so it warns "Default interpreter path … could not
# be resolved" at every start (2026-10-16) and then falls back to auto-discovery anyway.
# The Python extension works without it (python.useEnvironmentsExtension is off). Removed
# whenever a (re)install brought it back; skipped while code-server runs (its CLI asks for
# a restart before touching an extension the running server loaded).
remove_python_envs_extension() {
  pgrep -f "code-server --bind-addr" >/dev/null 2>&1 && return 0
  code-server --list-extensions 2>/dev/null | grep -qx 'ms-python.vscode-python-envs' || return 0
  code-server --uninstall-extension ms-python.vscode-python-envs >/dev/null 2>&1 \
    && echo "[ext] ms-python.vscode-python-envs removed (no native environment finder on this platform)" || true
}

# Run everything in the boot order the entrypoint always used. After a version install the
# stock bundle is back, so the patches and branding must follow it (they do).
codeserver_converge_all() {
  converge_codeserver_version || true
  remove_python_envs_extension || true
  converge_codeserver_settings "/home/physicar/.local/share/code-server/User/settings.json" || true
  patch_codeserver_webview_media || true
  patch_codeserver_webview_sw || true
  patch_codeserver_default_folder || true
  brand_codeserver || true
  return 0
}
