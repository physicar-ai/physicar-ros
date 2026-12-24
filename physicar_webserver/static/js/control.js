/* ===== Control Module ===== */
const CTRL = {
  // Config
  MAX_STEER: 0.349,          // rad (~20°) max steering
  MAX_PAN: 0.5236,           // rad (30°) - matches real kit max_pan
  MAX_TILT: 0.5236,          // rad (30°) - matches real kit max_tilt
  SEND_HZ: 30,               // control tick rate — sends only on change (plus the 0.4 s keep-alive), so idle costs nothing; a key press reaches the socket within ~33 ms (was 10 Hz / 100 ms until 2026-10-16)

  // State
  maxSpeed: 0.5,             // m/s, adjustable
  joy: { drive: { x: 0, y: 0 }, cam: { x: 0, y: 0 } },
  _sendTimer: null,
  _joyDragging: { drive: false, cam: false },
  _joyPointer: { drive: null, cam: null },

  init() {
    this._initJoystick('drive');
    this._initJoystick('cam');
    this._initKeyboard();
    this._sendTimer = setInterval(() => this._sendCommands(), 1000 / this.SEND_HZ);
    this._openStream('/speed');    // pre-connect before the first input
    this._openStream('/steering');
    // 25s keepalive ({} frame — ignored by the server): protects idle sockets
    // from NAT/tunnel idle timeouts. Not a value publish, so it never touches
    // the dead-man switch or robot state.
    setInterval(() => {
      for (const p in this._streams) {
        const ws = this._streams[p];
        if (ws && ws.readyState === WebSocket.OPEN) { try { ws.send('{}'); } catch (e) {} }
      }
    }, 25000);
  },

  setMaxSpeed(val) {
    this.maxSpeed = parseFloat(val);
    const label = $('ctrl-max-speed-val');
    if (label) label.textContent = this.maxSpeed.toFixed(1);
  },

  // ─── Joystick ─────────────────────────────────────────────
  _initJoystick(group) {
    const canvas = $(group === 'drive' ? 'ctrl-drive-canvas' : 'ctrl-cam-canvas');
    if (!canvas) return;

    const getPos = (e) => {
      const rect = canvas.getBoundingClientRect();
      const clientX = e.touches ? e.touches[0].clientX : e.clientX;
      const clientY = e.touches ? e.touches[0].clientY : e.clientY;
      // Normalize to -1..1
      let x = ((clientX - rect.left) / rect.width) * 2 - 1;
      let y = -(((clientY - rect.top) / rect.height) * 2 - 1); // Y up
      // Clamp to square [-1, 1]
      x = Math.max(-1, Math.min(1, x));
      y = Math.max(-1, Math.min(1, y));
      return { x, y };
    };

    const onStart = (e) => {
      e.preventDefault();
      this._joyDragging[group] = true;
      this._joyPointer[group] = e.pointerId ?? null;
      if (e.pointerId != null) canvas.setPointerCapture(e.pointerId);
      const pos = getPos(e);
      this.joy[group] = pos;
      this._drawJoystick(group);
    };

    const onMove = (e) => {
      if (!this._joyDragging[group]) return;
      if (!e.buttons) return onEnd();   // let go outside the page
      e.preventDefault();
      const pos = getPos(e);
      this.joy[group] = pos;
      this._drawJoystick(group);
    };

    const onEnd = (e) => {
      if (!this._joyDragging[group]) return;
      this._joyDragging[group] = false;
      this.joy[group] = { x: 0, y: 0 };
      this._drawJoystick(group);
    };

    canvas.addEventListener('pointerdown', onStart);
    canvas.addEventListener('pointermove', onMove);
    canvas.addEventListener('pointerup', onEnd);
    canvas.addEventListener('pointercancel', onEnd);
    canvas.addEventListener('pointerleave', onEnd);
    document.addEventListener('visibilitychange', () => { if (document.hidden) onEnd(); });

    // Initial draw
    requestAnimationFrame(() => this._drawJoystick(group));
  },

  _drawJoystick(group) {
    const canvas = $(group === 'drive' ? 'ctrl-drive-canvas' : 'ctrl-cam-canvas');
    if (!canvas) return;
    const rect = canvas.getBoundingClientRect();
    const rw = rect.width, rh = rect.height;
    if (rw < 10 || rh < 10) return;
    if (canvas.width !== rw || canvas.height !== rh) {
      canvas.width = rw;
      canvas.height = rh;
    }
    const ctx = canvas.getContext('2d');
    const w = canvas.width, h = canvas.height;
    const cx = w / 2, cy = h / 2;
    const halfSize = Math.min(w, h) / 2 - 2;   // labels live INSIDE the pad

    ctx.clearRect(0, 0, w, h);

    // Base pad: rounded square with a subtle fill
    const rad = Math.max(8, halfSize * 0.14);
    ctx.beginPath();
    if (ctx.roundRect) ctx.roundRect(cx - halfSize, cy - halfSize, halfSize * 2, halfSize * 2, rad);
    else ctx.rect(cx - halfSize, cy - halfSize, halfSize * 2, halfSize * 2);
    ctx.fillStyle = 'rgba(255,255,255,0.035)';
    ctx.fill();
    ctx.strokeStyle = 'rgba(128,128,128,0.3)';
    ctx.lineWidth = 1.5;
    ctx.stroke();

    // Cross guides + center dot
    ctx.beginPath();
    ctx.moveTo(cx - halfSize, cy); ctx.lineTo(cx + halfSize, cy);
    ctx.moveTo(cx, cy - halfSize); ctx.lineTo(cx, cy + halfSize);
    ctx.strokeStyle = 'rgba(128,128,128,0.12)';
    ctx.lineWidth = 1;
    ctx.stroke();
    ctx.beginPath();
    ctx.arc(cx, cy, 2, 0, Math.PI * 2);
    ctx.fillStyle = 'rgba(128,128,128,0.35)';
    ctx.fill();

    // Thumb (proportional — the page scales as a fixed 4:3 stage). The DRIVE
    // thumb mirrors the arrow keys while they drive (see _kbAnimate), so a
    // keyboard driver sees the same pad move that a pointer driver does.
    const kb = group === 'drive' && !this._joyDragging.drive && (this._kbShown.x !== 0 || this._kbShown.y !== 0 || this._getKeyboardDrive());
    const { x, y } = kb ? this._kbShown : this.joy[group];
    const tx = cx + x * halfSize;
    const ty = cy - y * halfSize; // Y inverted
    const thumbR = Math.max(8, halfSize * 0.18);

    // Line from center to thumb
    if (x !== 0 || y !== 0) {
      ctx.beginPath();
      ctx.moveTo(cx, cy);
      ctx.lineTo(tx, ty);
      ctx.strokeStyle = 'rgba(126,87,194,0.4)';
      ctx.lineWidth = 3;
      ctx.stroke();
    }

    // Thumb circle
    ctx.beginPath();
    ctx.arc(tx, ty, thumbR, 0, Math.PI * 2);
    const active = x !== 0 || y !== 0;
    ctx.fillStyle = active ? '#7e57c2' : 'rgba(128,128,128,0.3)';
    ctx.fill();
    ctx.strokeStyle = active ? 'rgba(126,87,194,0.6)' : 'rgba(128,128,128,0.15)';
    ctx.lineWidth = 2;
    ctx.stroke();

    // Direction labels INSIDE the pad edges (never clipped by the canvas)
    const fs = Math.max(9, halfSize * 0.11);
    ctx.font = '600 ' + fs + 'px sans-serif';
    ctx.fillStyle = 'rgba(150,150,160,0.5)';
    const inset = fs * 0.6;
    ctx.textAlign = 'center';
    ctx.textBaseline = 'top';
    ctx.fillText(group === 'drive' ? 'FWD' : 'UP', cx, cy - halfSize + inset);
    ctx.textBaseline = 'bottom';
    ctx.fillText(group === 'drive' ? 'BWD' : 'DN', cx, cy + halfSize - inset);
    ctx.textBaseline = 'middle';
    ctx.textAlign = 'left';
    ctx.fillText('L', cx - halfSize + inset, cy);
    ctx.textAlign = 'right';
    ctx.fillText('R', cx + halfSize - inset, cy);
    ctx.textAlign = 'center';   // restore defaults for other draw passes
    ctx.textBaseline = 'alphabetic';
  },

  // ─── Keyboard ─────────────────────────────────────────────
  _keys: {},

  _initKeyboard() {
    document.addEventListener('keydown', (e) => {
      if (e.target.tagName === 'INPUT' || e.target.tagName === 'SELECT' || e.target.tagName === 'TEXTAREA') return;
      if (!['ArrowUp', 'ArrowDown', 'ArrowLeft', 'ArrowRight'].includes(e.key)) return;
      e.preventDefault();
      this._keys[e.key] = true;
      this._kbAnimate();
    });
    document.addEventListener('keyup', (e) => {
      if (!['ArrowUp', 'ArrowDown', 'ArrowLeft', 'ArrowRight'].includes(e.key)) return;
      e.preventDefault();
      delete this._keys[e.key];
      this._kbAnimate();
    });
  },

  // Keyboard drive shown on the DRIVE pad: the thumb glides to where the
  // arrow keys put it (full deflection, like holding the stick at the edge)
  // and back to the center on release. Display only — the commands still come
  // from _getKeyboardDrive() in the send tick.
  _kbShown: { x: 0, y: 0 },
  _kbAnim: null,

  _kbTarget() {
    const k = this._keys;
    return { x: k['ArrowLeft'] ? -1 : k['ArrowRight'] ? 1 : 0, y: k['ArrowUp'] ? 1 : k['ArrowDown'] ? -1 : 0 };
  },

  _kbAnimate() {
    if (this._kbAnim) return;
    const step = () => {
      const t = this._kbTarget(), s = this._kbShown;
      s.x += (t.x - s.x) * 0.35;
      s.y += (t.y - s.y) * 0.35;
      if (Math.abs(t.x - s.x) < 0.02) s.x = t.x;
      if (Math.abs(t.y - s.y) < 0.02) s.y = t.y;
      this._drawJoystick('drive');
      this._kbAnim = (s.x !== t.x || s.y !== t.y) ? requestAnimationFrame(step) : null;
    };
    this._kbAnim = requestAnimationFrame(step);
  },

  _getKeyboardDrive() {
    const up = this._keys['ArrowUp'];
    const dn = this._keys['ArrowDown'];
    const lt = this._keys['ArrowLeft'];
    const rt = this._keys['ArrowRight'];
    if (!up && !dn && !lt && !rt) return null;
    const speed = up ? this.maxSpeed : dn ? -this.maxSpeed : 0;
    const steer = lt ? this.MAX_STEER : rt ? -this.MAX_STEER : 0;
    return { speed, steer };
  },

  // ─── Command Sending ──────────────────────────────────────
  // Everything starts at the sticks' rest position: nothing is sent until a stick (or an arrow
  // key) moves. null made every page load send 0/0 — pulling the camera off an aim set
  // elsewhere and stopping a drive this page does not own (e.g. POST /speed with duration).
  _lastSent: { speed: 0, steer: 0, pan: 0, tilt: 0 },

  _sendCommands() {
    // Only send if Control page is active
    const page = $('page-control');
    if (!page || !page.classList.contains('active')) {
      // If we were sending non-zero, send stop
      if (this._lastSent.speed !== 0 || this._lastSent.steer !== 0) {
        this._send({ speed: 0, steering: 0 });
        this._lastSent.speed = 0; this._lastSent.steer = 0;
      }
      return;
    }

    let speed = 0, steer = 0, pan = 0, tilt = 0;

    // Keyboard override, else joystick: y = speed, x = steering
    const kb = this._getKeyboardDrive();
    if (kb) {
      speed = kb.speed;
      steer = kb.steer;
    } else {
      speed = this.joy.drive.y * this.maxSpeed;
      steer = -this.joy.drive.x * this.MAX_STEER;
    }

    // Camera
    pan = -this.joy.cam.x * this.MAX_PAN;
    tilt = this.joy.cam.y * this.MAX_TILT;

    // Round to avoid float noise
    speed = Math.round(speed * 100) / 100;
    steer = Math.round(steer * 1000) / 1000;
    pan = Math.round(pan * 1000) / 1000;
    tilt = Math.round(tilt * 1000) / 1000;

    // Send only on change — batched into ONE request per tick (a joystick
    // drag used to cost up to 4 POSTs/tick through the tunnel proxy).
    // Exception: nonzero speed is re-sent every 0.4s even when unchanged (keep-alive) —
    // keeps the driver watchdog (cmd_timeout ~1s) from stopping a car that is
    // "driving with the stick held". It is a WS stream, so the extra cost is negligible.
    const body = {};
    const nowMs = Date.now();
    const driveChanged = speed !== this._lastSent.speed || steer !== this._lastSent.steer;
    const driveStale = speed !== 0 && (nowMs - (this._lastSent.driveAt || 0)) > 400;
    if (driveChanged || driveStale) {
      body.speed = speed;
      body.steering = steer;
      this._lastSent.speed = speed;
      this._lastSent.steer = steer;
      this._lastSent.driveAt = nowMs;
    }
    if (pan !== this._lastSent.pan || tilt !== this._lastSent.tilt) {
      body.pan = pan;
      body.tilt = tilt;
      this._lastSent.pan = pan;
      this._lastSent.tilt = tilt;
    }
    if (Object.keys(body).length) this._send(body);

    // Update UI
    $('ctrl-speed').textContent = speed.toFixed(2);
    $('ctrl-steer').textContent = Math.round(steer * 180 / Math.PI);
    $('ctrl-pan').textContent = Math.round(pan * 180 / Math.PI);
    $('ctrl-tilt').textContent = Math.round(tilt * 180 / Math.PI);
  },

  // ── Transport ──
  // Drive (speed/steering): WS /speed/stream + /steering/stream — a whole
  //   driving session costs one request through tunnels/proxies, and the
  //   server zeroes a non-zero value when the socket drops (dead-man switch).
  //   Falls back to the documented POST endpoints when the WS isn't up
  //   (same behavior, just more requests).
  // Camera (pan/tilt): occasional input — plain POST is enough, no stream.
  _streams: {},  // path -> WebSocket

  _openStream(path) {
    const cur = this._streams[path];
    if (cur && (cur.readyState === WebSocket.CONNECTING || cur.readyState === WebSocket.OPEN)) return cur;
    try {
      const ws = new WebSocket((location.protocol === 'https:' ? 'wss://' : 'ws://')
                               + location.host + path + '/stream');
      ws.onopen = () => {
        // Right after (re)connecting while this page drives: the server dead-man
        // may have zeroed the value during the drop — invalidate the on-change
        // filter so the next tick force-resends the current value. (Otherwise
        // holding the joystick steady across a reconnect means the value "never
        // changed" and would never be sent again.) A page at rest sends nothing:
        // a 0 would stop a drive it does not own.
        if (path === '/speed' && this._lastSent.speed !== 0) this._lastSent.speed = NaN;
        if (path === '/steering' && this._lastSent.steer !== 0) this._lastSent.steer = NaN;
      };
      ws.onclose = () => {
        if (this._streams[path] === ws) delete this._streams[path];
        // Middleboxes on the tunnel path drop sockets occasionally — if the
        // tab is visible, auto-reconnect so the pipe is ready before the next
        // input (hidden tabs reconnect lazily on the next send).
        if (!document.hidden) setTimeout(() => this._openStream(path), 3000);
      };
      ws.onerror = () => { try { ws.close(); } catch (e) {} };
      this._streams[path] = ws;
      return ws;
    } catch (e) {
      return null;
    }
  },

  _post(path, value) {
    fetch(path, {
      method: 'POST',
      headers: { 'Content-Type': 'application/json' },
      body: JSON.stringify({ value }),
    }).catch(() => {}); // fire-and-forget
  },

  _streamSend(path, value) {
    const ws = this._openStream(path); // reconnect for the next tick if dropped
    if (ws && ws.readyState === WebSocket.OPEN) {
      try { ws.send(JSON.stringify({ value })); return; } catch (e) {}
    }
    this._post(path, value); // connecting/unavailable — REST fallback
  },

  _send(fields) {
    if ('speed' in fields) this._streamSend('/speed', fields.speed);
    if ('steering' in fields) this._streamSend('/steering', fields.steering);
    if ('pan' in fields) this._post('/camera/pan', fields.pan);
    if ('tilt' in fields) this._post('/camera/tilt', fields.tilt);
  },
};

// Init when DOM ready (called from init block in index.html)
