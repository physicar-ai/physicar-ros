        let selectedSsid = '';
        let passwordVisible = false;
        let consolePassword = '';
        let modalPasswordVisible = false;
        let shiftActive = false;
        let shiftLocked = false;
        let symbolMode = false;
        let isConnecting = false;
        let selectedSecurity = '';
        let apPasswordRaw = '';
        let apPasswordVisible = false;

        // ─────────────────────────────────────────────────────────────────────
        // Confirm modal (replaces native confirm())
        // ─────────────────────────────────────────────────────────────────────
        // ── Touch tap-guard ──
        // A scroll fling on the touchscreen often ends within the browser's
        // click slop, so the "tap" lands on whatever row the finger left from
        // (password modals opening mid-scroll, stray Forget taps). Capture-
        // phase filter: a trusted pointer click only passes when the pointer
        // travelled < 12px since pointerdown and nothing scrolled in the last
        // 150ms. Keyboard-driven clicks (detail === 0) are never filtered.
        (function () {
            let downX = 0, downY = 0, downT = 0, clickT = 0, lastScrollT = 0, choiceT = -1000, closesChoice = false;
            // The press that closes an open choice does nothing else (unless it hits a
            // button). The browser has already closed it when the press gets here:
            // note until when it was open.
            const watchChoice = () => {
                if (!document.querySelector('select:open')) return;
                choiceT = performance.now();
                setTimeout(watchChoice, 100);
            };
            document.addEventListener('pointerdown', (e) => {
                downX = e.clientX; downY = e.clientY; downT = performance.now();
                closesChoice = downT - choiceT < 250 && !e.target.closest('button');
            }, true);
            // A press longer than ~0.6s is a "long press" to the browser, which
            // sends no click for it: a slow, firm press did nothing. Click for it
            // when the finger leaves where it went down.
            document.addEventListener('pointerup', (e) => {
                const now = performance.now(), start = downT;
                setTimeout(watchChoice, 150);
                if (e.pointerType !== 'touch' || now - start < 500 || now - lastScrollT < 150 || closesChoice) return;
                if (Math.hypot(e.clientX - downX, e.clientY - downY) > 12) return;
                setTimeout(() => {
                    if (clickT > start || e.target.closest(':disabled')) return;   // the browser did send one, or there is none
                    if (e.target.tagName === 'SELECT') e.target.showPicker();
                    else e.target.dispatchEvent(new MouseEvent('click', { bubbles: true, cancelable: true, view: window }));
                }, 60);
            }, true);
            document.addEventListener('scroll', () => {
                lastScrollT = performance.now();
            }, true);
            document.addEventListener('click', (e) => {
                clickT = performance.now();
                if (!e.isTrusted || e.detail === 0) return;
                const moved = Math.hypot(e.clientX - downX, e.clientY - downY) > 12;
                const justScrolled = performance.now() - lastScrollT < 150;
                if (moved || justScrolled || closesChoice) {
                    e.preventDefault();
                    e.stopPropagation();
                }
            }, true);
        })();

        // The browser reopens a broken stream by itself, but gives it up for good
        // when it gets an error for an answer (nginx, while the web server
        // restarts): then it is opened anew here.
        function openStream(url, onMessage) {
            let es = null, timer = null;
            (function open() {
                es = new EventSource(url);
                es.onmessage = onMessage;
                es.onerror = () => { if (es.readyState === EventSource.CLOSED) timer = setTimeout(open, 3000); };
            })();
            return { close() { clearTimeout(timer); es.close(); } };
        }

        function confirmModal(message, opts) {
          opts = opts || {};
          return new Promise((resolve) => {
            const overlay = document.createElement('div');
            overlay.className = 'kiosk-confirm-overlay';
            overlay.innerHTML = `<div class="kiosk-confirm">
              <div class="kiosk-confirm-body"></div>
              <div class="kiosk-confirm-actions">
                <button class="kiosk-confirm-btn cancel" data-act="cancel">${opts.cancelText || 'Cancel'}</button>
                <button class="kiosk-confirm-btn danger" data-act="ok">${opts.okText || 'OK'}</button>
              </div></div>`;
            overlay.querySelector('.kiosk-confirm-body').textContent = message;
            document.body.appendChild(overlay);
            function close(v) { overlay.remove(); document.removeEventListener('keydown', onKey); resolve(v); }
            function onKey(e) { if (e.key === 'Escape') close(false); else if (e.key === 'Enter') close(true); }
            overlay.addEventListener('click', (e) => {
              const t = e.target.closest('button[data-act]');
              if (t) close(t.dataset.act === 'ok');
              else if (e.target === overlay) close(false);
            });
            document.addEventListener('keydown', onKey);
          });
        }

        // ─────────────────────────────────────────────────────────────────────
        // Connect Spinner (shown during long-running wifi connect/activate)
        // ─────────────────────────────────────────────────────────────────────
        let _connectSpinnerSubTimer = null;
        function showConnectSpinner(msg, sub) {
            const ov = document.getElementById('connect-spinner');
            const m = document.getElementById('connect-spinner-msg');
            const s = document.getElementById('connect-spinner-sub');
            if (!ov) return;
            if (m) m.textContent = msg || 'Connecting…';
            if (s) s.textContent = sub || '';
            ov.classList.add('active');
            ov.setAttribute('aria-hidden', 'false');
            // After 8s, nudge the user that this can take a bit while wlan0 hops.
            if (_connectSpinnerSubTimer) clearTimeout(_connectSpinnerSubTimer);
            _connectSpinnerSubTimer = setTimeout(() => {
                if (s && ov.classList.contains('active') && !s.textContent) {
                    s.textContent = 'Still working… switching networks can take up to 30s.';
                }
            }, 8000);
        }
        function hideConnectSpinner() {
            const ov = document.getElementById('connect-spinner');
            if (!ov) return;
            ov.classList.remove('active');
            ov.setAttribute('aria-hidden', 'true');
            if (_connectSpinnerSubTimer) { clearTimeout(_connectSpinnerSubTimer); _connectSpinnerSubTimer = null; }
        }
        
        // ─────────────────────────────────────────────────────────────────────
        // Network Sub-tab Switching
        // ─────────────────────────────────────────────────────────────────────
        function switchNetTab(tab) {
            const panel = document.getElementById('panel-network');
            panel.querySelectorAll('.net-tab').forEach(t => t.classList.remove('active'));
            panel.querySelectorAll('.net-tab-panel').forEach(p => p.classList.remove('active'));
            panel.querySelector('.net-tab[data-nettab="' + tab + '"]').classList.add('active');
            document.getElementById('nettab-' + tab).classList.add('active');
            
            // Load data for the tab
            if (tab === 'internet') {
                loadNetworkInfo();
                loadInternetStatus();
            } else if (tab === 'ap') {
                loadApInfo();
            } else if (tab === 'bluetooth') {
                btPairedAnew();
            }
        }
        
        // ─────────────────────────────────────────────────────────────────────
        // Settings Sub-tab Switching
        // ─────────────────────────────────────────────────────────────────────
        function switchSetTab(tab) {
            const panel = document.getElementById('panel-settings');
            panel.querySelectorAll('.set-tab').forEach(t => t.classList.remove('active'));
            panel.querySelectorAll('.set-tab-panel').forEach(p => p.classList.remove('active'));
            panel.querySelector('[data-settab="' + tab + '"]').classList.add('active');
            document.getElementById('settab-' + tab).classList.add('active');
            
            if (tab === 'calibration') {
                loadCalibration();
            } else if (tab === 'sn') {
                loadSerial();
            }

            // Open joy live SSE only while joystick tab is visible.
            const jp = ensureKioskJoyPanel();
            if (jp) {
                if (tab === 'joystick') jp.open();
                else jp.close();
            }
            if (tab !== 'joystick') closeKioskJoyModal();
        }

        // ─────────────────────────────────────────────────────────────────────
        // Joystick Settings (shared joy_settings.js module)
        // ─────────────────────────────────────────────────────────────────────
        let _kioskJoyPanel = null;
        function ensureKioskJoyPanel() {
            if (_kioskJoyPanel) return _kioskJoyPanel;
            if (typeof createJoyPanel !== 'function') return null;
            _kioskJoyPanel = createJoyPanel({
                liveId: 'kiosk-joy-live',
                mapId: 'kiosk-joy-map',
                tuneId: 'kiosk-joy-tune',
                enabledId: 'kiosk-joy-enabled',
                connectedId: 'kiosk-joy-conn',
            });
            return _kioskJoyPanel;
        }
        function kioskJoyToggleEnabled() {
            const jp = ensureKioskJoyPanel(); if (jp) jp.toggleEnabled();
        }
        function kioskJoyReset() {
            const jp = ensureKioskJoyPanel(); if (jp) jp.reset();
        }

        // Joystick sub-modals (Live Input / Mapping / Limits)
        function openKioskJoyModal(kind) {
            const id = { live: 'joy-live-modal', map: 'joy-map-modal', tune: 'joy-tune-modal' }[kind];
            if (!id) return;
            const m = document.getElementById(id);
            if (m) m.classList.add('active');
        }
        function closeKioskJoyModal() {
            ['joy-live-modal','joy-map-modal','joy-tune-modal'].forEach(id => {
                const m = document.getElementById(id); if (m) m.classList.remove('active');
            });
        }

        // ─────────────────────────────────────────────────────────────────────
        // AP Info
        // ─────────────────────────────────────────────────────────────────────
        async function loadApInfo() {
            try {
                const res = await fetch('/network/ap');
                const data = await res.json();
                document.getElementById('ap-ssid').textContent = data.ssid || '-';
                apPasswordRaw = data.password || '';
                document.getElementById('ap-password').textContent = apPasswordVisible ? apPasswordRaw : '••••••••';
                // ap-url is hard-coded to the fixed cert domain in the HTML
                // (https://real.physicar.ai) — don't overwrite it with the
                // mDNS name from the backend.
            } catch (e) {
                console.error('Failed to load AP info:', e);
            }
        }
        
        function toggleApPassword() {
            apPasswordVisible = !apPasswordVisible;
            document.getElementById('ap-password').textContent = apPasswordVisible ? apPasswordRaw : '••••••••';
        }
        
        // ─────────────────────────────────────────────────────────────────────
        // Internet Status
        // ─────────────────────────────────────────────────────────────────────
        async function loadInternetStatus() {
            try {
                const res = await fetch('/network/internet');
                const data = await res.json();
                applyInternetStatus(data);
                return true;
            } catch (e) {
                console.error('Failed to load internet status:', e);
            }
        }
        
        function applyInternetStatus(data) {
            const el = document.getElementById('internet-status');
            if (!el) return;
            const online = !!(data && (data.wifi || data.ethernet));
            if (online) {
                const sources = [];
                if (data.wifi) sources.push('WiFi');
                if (data.ethernet) sources.push('LAN');
                el.textContent = 'Connected (' + sources.join(', ') + ')';
                el.className = 'net-value net-status online';
            } else {
                el.textContent = 'Disconnected';
                el.className = 'net-value net-status offline';
            }
        }
        
        // Toast notification
        let _toastTimer = null;
        function showToast(message, type) {
            const toast = document.getElementById('toast');
            toast.textContent = message;
            toast.className = 'toast ' + (type === true ? 'error' : type || 'success') + ' show';
            clearTimeout(_toastTimer);
            _toastTimer = setTimeout(() => { toast.classList.remove('show'); }, 3000);
        }
        
        // Status message in modal
        function setStatus(message, type) {
            const status = document.getElementById('status-msg');
            status.className = 'status-msg ' + type;
            if (type === 'connecting') {
                // the message can hold a network name: text, never markup
                status.innerHTML = '<div class="spinner"></div>';
                status.appendChild(document.createTextNode(message));
            } else {
                status.textContent = message;
            }
        }
        
        function clearStatus() {
            const status = document.getElementById('status-msg');
            status.className = 'status-msg';
            status.textContent = '';
        }
        
        // Keyboard layouts
        const layouts = {
            lower: [
                ['1','2','3','4','5','6','7','8','9','0'],
                ['q','w','e','r','t','y','u','i','o','p'],
                ['a','s','d','f','g','h','j','k','l'],
                ['⇧','z','x','c','v','b','n','m','⌫'],
                ['!@#','Space','Enter']
            ],
            upper: [
                ['1','2','3','4','5','6','7','8','9','0'],
                ['Q','W','E','R','T','Y','U','I','O','P'],
                ['A','S','D','F','G','H','J','K','L'],
                ['⇧','Z','X','C','V','B','N','M','⌫'],
                ['!@#','Space','Enter']
            ],
            symbol: [
                ['!','@','#','$','%','^','&','*','(',')'],
                ['-','_','=','+','[',']','{','}','|','\\'],
                ['`','~',';',':','\'','"',',','.','/','?'],
                ['<','>','⌫'],
                ['abc','Space','Enter']
            ]
        };
        
        // Active keyboard target — the text field that was last chosen.
        let activeKbTarget = null;
        const KB_INPUT_IDS = ['wifi-password', 'wifi-identity', 'kiosk-pw-new'];
        const KB_RENDER_IDS = ['keyboard', 'keyboard-pw'];
        document.addEventListener('focusin', (e) => {
            if (e.target && KB_INPUT_IDS.includes(e.target.id)) {
                activeKbTarget = e.target;
            }
        });

        function renderKeyboard() {
            const layout = symbolMode ? layouts.symbol : (shiftActive ? layouts.upper : layouts.lower);

            // Per-keyboard layout adjustments.
            // Console password disallows spaces (host script strips whitespace),
            // so the password keyboard renders without a Space key.
            const layoutFor = (kbId) => {
                if (kbId !== 'keyboard-pw') return layout;
                return layout.map(row => row.filter(k => k !== 'Space'));
            };

            const buildHtml = (rows) => rows.map(row => {
                return '<div class="keyboard-row">' + row.map(key => {
                    let cls = 'key';
                    if (key === '⇧') {
                        cls += ' fn shift';
                        if (shiftLocked) cls += ' locked';
                        else if (shiftActive) cls += ' active';
                    }
                    else if (key === '⌫') cls += ' fn bksp';
                    else if (key === 'Space') cls += ' space';
                    else if (key === '!@#' || key === 'abc') cls += ' fn shift';
                    else if (key === 'Enter') cls += ' fn';

                    const display = key === 'Space' ? '␣' : (key === '⇧' && shiftLocked ? '⇪' : key);
                    return '<div class="' + cls + '" data-key="' + key + '">' + display + '</div>';
                }).join('') + '</div>';
            }).join('');

            KB_RENDER_IDS.forEach(id => {
                const kb = document.getElementById(id);
                if (!kb) return;
                kb.innerHTML = buildHtml(layoutFor(id));
            });
        }

        // A key acts when the finger goes down, each finger for itself: the
        // browser's click loses both letters when two thumbs overlap, and every
        // press longer than ~0.6s. A press in a gap goes to the nearest key.
        // The text field keeps its focus. Holding ⌫ goes on deleting.
        KB_RENDER_IDS.forEach(id => {
            const kb = document.getElementById(id);
            if (!kb) return;
            const release = new Map();   // pointer → what to do when it leaves
            const nearestKey = (x, y) => {
                let best = null, bestD = 30 * 30;
                kb.querySelectorAll('.key').forEach(el => {
                    const r = el.getBoundingClientRect();
                    const dx = Math.max(r.left - x, 0, x - r.right), dy = Math.max(r.top - y, 0, y - r.bottom);
                    if (dx * dx + dy * dy < bestD) { bestD = dx * dx + dy * dy; best = el; }
                });
                return best;
            };
            ['touchstart', 'mousedown'].forEach(t => kb.addEventListener(t, (e) => e.preventDefault(), { passive: false }));
            kb.addEventListener('pointerdown', (e) => {
                const el = nearestKey(e.clientX, e.clientY);
                if (!el) return;
                let repeat = null;
                el.classList.add('pressed');
                release.set(e.pointerId, () => { el.classList.remove('pressed'); clearTimeout(repeat); });
                if (el.dataset.key === '⌫') {
                    const again = () => { handleKey('⌫', kb); repeat = setTimeout(again, 80); };
                    repeat = setTimeout(again, 500);
                }
                handleKey(el.dataset.key, kb);
            });
            ['pointerup', 'pointercancel'].forEach(t => window.addEventListener(t, (e) => {
                if (release.has(e.pointerId)) { release.get(e.pointerId)(); release.delete(e.pointerId); }
            }));
        });

        function handleKey(key, kbEl) {
            if (isConnecting) return; // Block input while connecting

            // Pick the input bound to this keyboard.
            // - keyboard-pw → kiosk-pw-new
            // - keyboard    → the last chosen of wifi-identity / wifi-password (default password)
            let input;
            if (kbEl && kbEl.id === 'keyboard-pw') {
                input = document.getElementById('kiosk-pw-new');
            } else {
                const identityInput = document.getElementById('wifi-identity');
                input = (activeKbTarget === identityInput) ? identityInput : document.getElementById('wifi-password');
            }
            if (!input) return;
            if (document.activeElement !== input) input.focus();
            // Write where the cursor is; what is selected is replaced.
            const from = input.selectionStart, to = input.selectionEnd;
            const write = (text) => input.setRangeText(text, from, to, 'end');

            // Hide error message when input starts (WiFi modal status)
            if (typeof clearStatus === 'function') clearStatus();
            // pw status reset is handled by refreshKioskPwUi() at the
            // bottom of this function whenever the pw input changes.

            if (key === '⇧') {
                if (shiftLocked) {
                    shiftLocked = false;
                    shiftActive = false;
                } else if (shiftActive) {
                    shiftLocked = true;
                } else {
                    shiftActive = true;
                }
                renderKeyboard();
            } else if (key === '!@#') {
                symbolMode = true;
                renderKeyboard();
            } else if (key === 'abc') {
                symbolMode = false;
                renderKeyboard();
            } else if (key === '⌫') {
                input.setRangeText('', from < to ? from : Math.max(0, from - 1), to, 'end');
            } else if (key === 'Space') {
                // Console password disallows spaces (host script strips whitespace).
                if (kbEl && kbEl.id === 'keyboard-pw') return;
                write(' ');
            } else if (key === 'Enter') {
                if (kbEl && kbEl.id === 'keyboard-pw') {
                    if (typeof changeConsolePassword === 'function') changeConsolePassword();
                } else {
                    connectWifi();
                }
            } else {
                write(key);
                if (shiftActive && !shiftLocked && !symbolMode) {
                    shiftActive = false;
                    renderKeyboard();
                }
            }
            // After any value change in the console-password input,
            // re-validate and gate the Change button.
            if (kbEl && kbEl.id === 'keyboard-pw' && typeof refreshKioskPwUi === 'function') {
                refreshKioskPwUi();
            }
        }
        
        // Navigation
        // App panels load their iframe only when clicked, and unload (about:blank)
        // when navigating away — keeps idle CPU/battery low and ensures
        // re-clicking an already-active app gives a clean reload.
        const iframeSrcs = {
            'display-vnc': '/vnc',
            'display-myapp': '/myapp',
        };

        // An empty frame is white: the dark panel stays until the page in the
        // frame has come (1 s at most, a page may go on loading for long).
        let _frameTimer = null;
        function hideUntilLoaded(frame) {
            const show = () => { frame.style.visibility = ''; };
            frame.style.visibility = 'hidden';
            frame.onload = () => { if (frame.contentWindow.location.href !== 'about:blank') show(); };
            clearTimeout(_frameTimer);
            _frameTimer = setTimeout(show, 1000);
        }

        // MyApp liveness — parity with /app (app.html): the offline
        // placeholder polls itself back to life, but a RUNNING app that dies
        // leaves its last page frozen in the iframe. While the My App panel
        // is visible, follow the server's /proc port watch over SSE and
        // reload the frame on every up↔down transition and on a new
        // listener id while up (a program that took the port over from
        // another). Closed when the panel is left, so the idle kiosk holds
        // no extra stream.
        let _myappES = null;
        let _myappWas = null;
        function startMyappWatch() {
            if (_myappES) return;
            _myappWas = null;
            _myappES = openStream('/states?stream=true&include=myapp', (ev) => {
                let d;
                try { d = JSON.parse(ev.data); } catch { return; }
                if (!d || !d.myapp) return;
                const now = d.myapp.up ? 'up ' + d.myapp.id : 'down';
                if (_myappWas !== null && now !== _myappWas) {
                    const f = document.getElementById('iframe-myapp');
                    if (f && f.src && f.src !== 'about:blank') {
                        hideUntilLoaded(f);
                        try { f.contentWindow.location.reload(); }
                        catch (e) { f.src = iframeSrcs['display-myapp']; }
                    }
                }
                _myappWas = now;
            });
        }
        function stopMyappWatch() {
            if (_myappES) { _myappES.close(); _myappES = null; }
            _myappWas = null;
        }

        // Monotonic token: any in-flight reload that doesn't match the
        // current token is dropped, so rapid clicks can't leave a hidden
        // iframe loaded in the background.
        let appNavToken = 0;

        function unloadAllAppIframes() {
            Object.keys(iframeSrcs).forEach(p => {
                const f = document.getElementById('iframe-' + p.replace('display-', ''));
                if (f && f.src && f.src !== 'about:blank') f.src = 'about:blank';
            });
        }

        document.querySelectorAll('.nav-btn[data-panel]').forEach(btn => {
            btn.onclick = () => {
                const panel = btn.dataset.panel;
                const wasActive = btn.classList.contains('active');
                const myToken = ++appNavToken;
                document.querySelectorAll('.nav-btn').forEach(b => b.classList.remove('active'));
                document.querySelectorAll('.panel').forEach(p => p.classList.remove('active'));
                btn.classList.add('active');
                const panelId = 'panel-' + panel;
                document.getElementById(panelId).classList.add('active');

                if (panel === 'display-myapp') startMyappWatch();
                else stopMyappWatch();
                if (panel === 'network') startNetworkWatch();
                else stopNetworkWatch();

                if (iframeSrcs[panel]) {
                    // Clicked an Apps button: ensure all OTHER app iframes
                    // are unloaded, then (re)load just this one.
                    Object.keys(iframeSrcs).forEach(p => {
                        if (p === panel) return;
                        const f = document.getElementById('iframe-' + p.replace('display-', ''));
                        if (f && f.src && f.src !== 'about:blank') f.src = 'about:blank';
                    });
                    const frame = document.getElementById('iframe-' + panel.replace('display-', ''));
                    hideUntilLoaded(frame);
                    if (wasActive) {
                        // Re-click on already-active app → force refresh.
                        frame.src = 'about:blank';
                        setTimeout(() => {
                            if (myToken !== appNavToken) return;  // user navigated away
                            frame.src = iframeSrcs[panel];
                        }, 0);
                    } else {
                        frame.src = iframeSrcs[panel];
                    }
                } else {
                    // Non-app panel: free all app iframes.
                    unloadAllAppIframes();
                }

                if (panel === 'network') {
                    loadApInfo();
                    loadNetworkInfo();
                    loadInternetStatus();
                } else if (panel === 'settings') {
                    loadCalibration();
                    loadSerial();
                }
            };
        });

        // Auto-refresh network every 30s
        setInterval(() => {
            const activePanel = document.querySelector('.nav-btn.active');
            if (activePanel && activePanel.dataset.panel === 'network') {
                loadApInfo();
                loadNetworkInfo();
                loadInternetStatus();
            }
        }, 30000);
        
        function toggleModalPassword() {
            modalPasswordVisible = !modalPasswordVisible;
            const input = document.getElementById('wifi-password');
            input.type = modalPasswordVisible ? 'text' : 'password';
            // To correct it now: nothing selected, the cursor at the end.
            input.focus();
            input.setSelectionRange(input.value.length, input.value.length);
        }

        // This screen never scrolls: a list that is longer than its place comes in
        // pages, turned with two large arrows (only there when one is not enough).
        function listPages(bar, perPage, draw) {
            bar.innerHTML = '<button type="button" aria-label="Previous">‹</button><span></span><button type="button" aria-label="Next">›</button>';
            const [prev, label, next] = bar.children;
            let page = 0;
            prev.onclick = () => { page--; draw(); };
            next.onclick = () => { page++; draw(); };
            return {
                first() { page = 0; },
                // the entries of the open page
                of(all) {
                    const pages = Math.max(1, Math.ceil(all.length / perPage));
                    page = Math.max(0, Math.min(page, pages - 1));
                    bar.hidden = pages === 1;
                    label.textContent = (page + 1) + ' / ' + pages;
                    prev.disabled = page === 0;
                    next.disabled = page === pages - 1;
                    return all.slice(page * perPage, (page + 1) * perPage);
                },
            };
        }

        // While a list is open nothing moves under the finger: an entry keeps its
        // place, a new one comes at the end, one that is no longer there is marked.
        function keepPlaces(shown, now, key, order) {
            const left = new Map(now.map(n => [n[key], n]));
            const kept = shown.map(o => {
                const n = left.get(o[key]);
                left.delete(o[key]);
                return n || { ...o, gone: true };
            });
            return [...kept, ...[...left.values()].sort(order)];
        }

        // WiFi Popup
        let connectedSsid = '';
        let _wifiShown = [];        // networks on the list, in the order of the rows
        let _wifiSaved = new Map(); // ssid → saved connection
        let _wifiListRun = 0, _wifiListTimer = null, _wifiListSince = 0;
        const _wifiPages = listPages(document.getElementById('wifi-pages'), 6, drawWifiList);

        function openWifiPopup(keepRows) {
            if (!keepRows) {
                _wifiShown = [];
                _wifiPages.first();
                document.getElementById('wifi-pages').hidden = true;
                document.getElementById('wifi-popup-list').innerHTML = '<div class="wifi-popup-scanning">Scanning...</div>';
            }
            document.getElementById('wifi-popup').classList.add('active');
            _wifiListSince = performance.now();
            updateWifiList(true);
            updateWifiPopupCloseAffordance();
        }

        function closeWifiPopup() {
            document.getElementById('wifi-popup').classList.remove('active');
            clearTimeout(_wifiListTimer);
            _wifiListRun++;
        }

        // Close affordance is always the standard ✕ — the old online-gated
        // "Skip" link ran the exact same action but looked like a different
        // control, inconsistent with every other modal.
        function updateWifiPopupCloseAffordance() {
            const xBtn = document.getElementById('wifi-popup-close');
            const skip = document.getElementById('wifi-popup-skip');
            if (xBtn) xBtn.style.display = '';
            if (skip) skip.style.display = 'none';
        }

        // While the list is open it is read again every few seconds (the robot scans
        // meanwhile) and brought up to date in place: a row never moves under the
        // finger, a network found later is added at the end. Opening it starts a new
        // scan (one takes up to 4 s); while it stays open there is one every 15 s,
        // after three minutes one every 2 minutes (as often as NetworkManager searches
        // by itself while no Wi-Fi is joined).
        async function updateWifiList(opened) {
            clearTimeout(_wifiListTimer);
            if (!document.getElementById('wifi-popup').classList.contains('active')) return;   // closed meanwhile
            const run = ++_wifiListRun;
            const get = (url) => fetch(url).then(r => r.ok ? r.json() : null).catch(() => null);
            const [info, saved, networks] = await Promise.all([
                get('/network/info'), get('/network/wifi/saved'), get('/network/wifi/scan?wait=false'
                    + (opened ? '&every=4' : performance.now() - _wifiListSince > 180000 ? '&every=120' : ''))]);
            if (run !== _wifiListRun) return;   // closed, or asked again meanwhile
            if (info) applyNetworkInfo(info);
            if (saved) _wifiSaved = new Map(saved.map(c => [c.ssid, c]));
            // New ones: the connected one, saved ones, then by signal strength.
            if (networks) _wifiShown = keepPlaces(_wifiShown, networks, 'ssid', (a, b) =>
                (b.ssid === connectedSsid) - (a.ssid === connectedSsid)
                || _wifiSaved.has(b.ssid) - _wifiSaved.has(a.ssid) || b.signal - a.signal);
            _wifiListTimer = setTimeout(updateWifiList, drawWifiList() ? 1500 : 4000);
        }

        // Rows, then one line that says whether more can come (a scan takes some
        // seconds; a robot that is connected knows only its own network at first).
        function drawWifiList() {
            const list = document.getElementById('wifi-popup-list'), last = list.lastElementChild;
            const rows = _wifiPages.of(_wifiShown).map(wifiRow);
            rows.forEach((row, i) => {
                const old = list.children[i];
                if (old === last) list.insertBefore(row, last);
                else if (old.outerHTML !== row.outerHTML) old.replaceWith(row);
            });
            while (list.children[rows.length] !== last) list.children[rows.length].remove();
            const scanning = performance.now() - _wifiListSince < 8000;
            last.textContent = scanning ? 'Scanning...' : rows.length ? '' : 'No networks found';
            return scanning;
        }

        // Network and connection names come from the air: they go in as
        // text and as listener arguments, never into markup or handler code.
        function wifiRow(n) {
            const isConnected = n.ssid === connectedSsid;
            const savedConn = _wifiSaved.get(n.ssid);
            const bars = n.signal > -50 ? 4 : n.signal > -60 ? 3 : n.signal > -70 ? 2 : 1;
            const signalBars = [1,2,3,4].map(i =>
                '<span style="height:' + (i*4) + 'px" class="' + (i <= bars ? '' : 'dim') + '"></span>'
            ).join('');
            const secIcon = n.security === 'open' ? '' :
                n.security === 'enterprise' ? '<span class="security-icon" title="Enterprise">🏢</span>' :
                '<span class="security-icon" title="Password required">🔒</span>';
            const freqBadge = n.frequency > 5000 ? '<span style="color:#888;font-size:0.8rem;margin-right:8px;">5G</span>' : '';
            const forgetBtn = savedConn
                ? '<button class="wifi-popup-forget" title="Forget saved network" aria-label="Forget"><svg width="18" height="18" viewBox="0 0 24 24" fill="none" stroke="currentColor" stroke-width="2" stroke-linecap="round" stroke-linejoin="round"><polyline points="3 6 5 6 21 6"/><path d="M19 6l-2 14a2 2 0 0 1-2 2H9a2 2 0 0 1-2-2L5 6"/><path d="M10 11v6"/><path d="M14 11v6"/><path d="M9 6V4a2 2 0 0 1 2-2h2a2 2 0 0 1 2 2v2"/></svg></button>'
                : '';
            const item = document.createElement('div');
            item.className = 'wifi-popup-item' + (isConnected ? ' connected' : '') + (savedConn ? ' saved' : '') + (n.gone ? ' gone' : '');
            item.innerHTML = (isConnected ? '<span class="connected-icon">✔</span>' : '')
                + '<span class="ssid"></span>'
                + secIcon + freqBadge
                + '<div class="signal-bars">' + signalBars + '</div>'
                + forgetBtn;
            item.querySelector('.ssid').textContent = n.ssid;
            // Connected items: no click handler (already connected, nothing to do).
            // Saved items: activate via stored credentials (no password prompt).
            // Other items: open password modal as before.
            if (isConnected) {
                // nothing
            } else if (savedConn) {
                item.addEventListener('click', () => activateSavedWifi(savedConn.name, n.ssid, n.security));
            } else {
                item.addEventListener('click', () => selectWifi(n.ssid, n.security));
            }
            if (savedConn) {
                item.querySelector('.wifi-popup-forget').addEventListener('click', (event) => {
                    event.stopPropagation(); forgetWifi(savedConn.name, n.ssid);
                });
            }
            return item;
        }

        // Asks the robot to join a network and waits for the outcome: '' when it is
        // connected, else what went wrong.
        //
        // Note: switching wlan0 from one AP to another can drop the in-flight
        // HTTP fetch (Chromium's NetworkChangeNotifier kills the request) while
        // the backend goes on. Then the robot is asked how it ended.
        async function joinWifi(url, body, ssid) {
            showConnectSpinner('Connecting to ' + ssid + '…');
            let status = 0, detail = '';
            try {
                const res = await fetch(url, {
                    method: 'POST',
                    headers: { 'Content-Type': 'application/json' },
                    body: JSON.stringify(body),
                });
                status = res.status;
                if (!res.ok) detail = (await res.json().catch(() => ({}))).detail || 'Connection failed';
            } catch (e) {
                detail = 'Connection failed';
                for (let i = 0; i < 12; i++) {
                    await new Promise(r => setTimeout(r, 750));
                    try {
                        const last = await fetch('/network/wifi/last').then(r => r.json());
                        if ((last.ssid || last.name) === (body.ssid || body.name)) ({ status, detail } = last);
                        break;
                    } catch {}
                }
            }
            if (!detail) {
                // The cover goes when the page behind it shows the new state (the
                // change of network can cost these requests, too: ask again).
                const shown = async () => {
                    for (let i = 0; i < 15; i++) {
                        if ((await Promise.all([loadNetworkInfo(), loadInternetStatus()])).every(Boolean)) return;
                        await new Promise(r => setTimeout(r, 300));
                    }
                };
                await Promise.race([shown(), new Promise(r => setTimeout(r, 5000))]);
                closeWifiPopup();
                document.getElementById('wifi-modal').classList.remove('active');
            }
            hideConnectSpinner();
            if (!detail) showToast('Connected to ' + ssid, 'success');
            return detail && { status, detail };
        }

        // Activate a saved network via stored credentials. If NM rejects
        // (e.g. AP changed password), fall back to the password modal so the
        // user can retype. The list stays open under the question and the wait.
        async function activateSavedWifi(name, ssid, security) {
            if (!(await confirmModal('Switch Wi-Fi to "' + ssid + '"?', { okText: 'Connect' }))) return;
            const failed = await joinWifi('/network/wifi/activate', { name }, ssid);
            if (failed && failed.status === 401) {
                selectWifi(ssid, security);
                setStatus('Wrong password. Please try again.', 'error');
            } else if (failed) {
                showToast(failed.detail, 'error');
            }
        }

        async function forgetWifi(name, ssid) {
            if (!(await confirmModal('Forget saved network "' + ssid + '"?', { okText: 'Forget' }))) return;
            try {
                const res = await fetch('/network/wifi/saved/' + encodeURIComponent(name), { method: 'DELETE' });
                if (!res.ok) {
                    const d = await res.json().catch(() => ({}));
                    showToast('Forget failed: ' + (d.detail || res.status), 'error');
                } else {
                    showToast('Forgot ' + ssid, 'success');
                }
            } catch (e) {
                showToast('Network error: ' + e.message, 'error');
            }
            updateWifiList();
        }

        function selectWifi(ssid, security) {
            if (security === 'open') { connectWifiDirect(ssid); return; }
            closeWifiPopup();
            selectedSsid = ssid;
            selectedSecurity = security;
            document.getElementById('modal-ssid').textContent = ssid;
            document.getElementById('wifi-password').value = '';
            document.getElementById('wifi-password').type = 'password';
            document.getElementById('wifi-identity').value = '';
            modalPasswordVisible = false;
            shiftActive = false;
            shiftLocked = false;
            symbolMode = false;
            clearStatus();
            
            // Show/hide identity field for enterprise
            const identityWrapper = document.getElementById('identity-wrapper');
            if (security === 'enterprise') {
                identityWrapper.classList.remove('hidden');
            } else {
                identityWrapper.classList.add('hidden');
            }
            
            document.getElementById('wifi-modal').classList.add('active');
            renderKeyboard();
            // Focus appropriate field
            if (security === 'enterprise') {
                document.getElementById('wifi-identity').focus();
            } else {
                document.getElementById('wifi-password').focus();
            }
        }
        
        function closeModal() {
            if (isConnecting) return; // Don't close while connecting
            document.getElementById('wifi-modal').classList.remove('active');
            clearStatus();
            // Back to the network list as it was, to pick a different one.
            openWifiPopup(true);
        }
        
        async function connectWifi() {
            if (isConnecting) return;
            const password = document.getElementById('wifi-password').value;
            const identity = document.getElementById('wifi-identity').value;
            const missing = (field, text) => { setStatus(text, 'error'); document.getElementById(field).focus(); };

            if (selectedSecurity === 'enterprise' && !identity) return missing('wifi-identity', 'Please enter username (ID)');
            if (!password) return missing('wifi-password', 'Please enter the password');
            if (selectedSecurity === 'wpa' && password.length < 8) return missing('wifi-password', 'Password must be 8–63 characters.');
            
            isConnecting = true;
            clearStatus();
            const body = { ssid: selectedSsid, password };
            if (selectedSecurity === 'enterprise') body.identity = identity;
            const failed = await joinWifi('/network/wifi/connect', body, selectedSsid);
            isConnecting = false;
            if (failed) {
                setStatus(failed.status === 401 ? failed.detail + '. Please try again.' : failed.detail, 'error');
                // What was typed stays: the eye shows it, ⌫ corrects it.
                document.getElementById('wifi-password').focus();
            }
        }
        
        // Open network: nothing to type.
        async function connectWifiDirect(ssid) {
            const failed = await joinWifi('/network/wifi/connect', { ssid }, ssid);
            if (failed) showToast(failed.detail, 'error');
        }
        
        async function loadNetworkInfo() {
            try {
                const res = await fetch('/network/info');
                applyNetworkInfo(await res.json());
                return true;
            } catch (e) {
                console.error('Failed to load network info:', e);
            }
        }

        function applyNetworkInfo(data) {
            connectedSsid = data.wifi_ssid || '';
            document.getElementById('net-wifi-ssid').textContent = connectedSsid || 'Not connected';
            document.getElementById('net-wifi-ip').textContent = data.wifi_ip || '-';
            document.getElementById('net-eth-ip').textContent = data.eth_ip || '-';

            // Pane visibility: WiFi is "connected" as soon as we are associated
            // (have an SSID), regardless of internet reachability or DHCP state.
            // Internet reachability is shown separately in the Internet row.
            const wifiOn = !!connectedSsid;
            document.getElementById('wifi-pane-connected').style.display = wifiOn ? '' : 'none';
            document.getElementById('wifi-pane-disconnected').style.display = wifiOn ? 'none' : '';
            const ethOn = !!data.eth_ip;
            document.getElementById('eth-pane-connected').style.display = ethOn ? '' : 'none';
            document.getElementById('eth-pane-disconnected').style.display = ethOn ? 'none' : '';
        }
        
        async function refreshNetwork() {
            const btn = document.querySelector('#panel-network .btn-refresh');
            btn.classList.add('spinning');
            
            await Promise.all([
                loadApInfo(),
                loadNetworkInfo(),
                loadInternetStatus(),
                btPairedAnew(),
            ]);
            
            btn.classList.remove('spinning');
        }

        // /network/stream: changes made from any other tab/device, and host events
        // at the next server poll (e.g. LAN cable plug/unplug). Only while the
        // Network panel is open: for each poll, every 5 s, the robot starts some
        // 15 programs (nmcli, bluetoothctl).
        function applyNetworkSnapshot(snap) {
            if (!snap || typeof snap !== 'object') return;
            if (snap.info && !snap.info.error) applyNetworkInfo(snap.info);
            if (snap.internet && !snap.internet.error) applyInternetStatus(snap.internet);
            if (snap.ap) {
                const data = snap.ap;
                document.getElementById('ap-ssid').textContent = data.ssid || '-';
                apPasswordRaw = data.password || '';
                document.getElementById('ap-password').textContent = apPasswordVisible ? apPasswordRaw : '••••••••';
                // ap-url stays hard-coded to https://real.physicar.ai in HTML.
            }
            if ('bt_status' in snap) btApplyStatus(snap.bt_status);
            if ('bt_devices' in snap) btApplyPaired(snap.bt_devices || []);
        }
        let _networkES = null;
        function startNetworkWatch() {
            if (_networkES) return;
            _networkES = openStream('/network/stream', (e) => {
                try { applyNetworkSnapshot(JSON.parse(e.data)); } catch {}
            });
        }
        function stopNetworkWatch() {
            if (_networkES) { _networkES.close(); _networkES = null; }
        }
        startNetworkWatch();   // the page opens on this panel
        
        async function loadPassword() {
            try {
                const res = await fetch('/network/password');
                const data = await res.json();
                consolePassword = data.password;
            } catch (e) {
                consolePassword = 'Error';
            }
        }

        // ─────────────────────────────────────────────────────────────────────
        // Settings > Info: the values and a QR code with the same as text (GET /kiosk/sn).
        // Read when Settings or the tab is opened, and when a calibration changes
        // while the tab is open (made elsewhere, or still on its way to the driver).
        // ─────────────────────────────────────────────────────────────────────
        async function loadSerial() {
            let sn;
            try { sn = await (await fetch('/kiosk/sn')).json(); } catch { return; }
            document.getElementById('kiosk-sn-value').textContent = sn.serial || '(unavailable)';
            document.getElementById('kiosk-sn-wifi').textContent = sn.wifi_mac || '—';
            document.getElementById('kiosk-sn-lan').textContent = sn.lan_mac || '—';
            // Nobody has calibrated since the card was written: a word, not a row of factory values
            const cal = sn.calibration;
            document.getElementById('kiosk-sn-cal').innerHTML = !cal ? '<div class="sn-value">None</div>' : [
                ['Reverse Direction', cal.reverse_direction ? 'On' : 'Off'], ['Speed Gain', cal.speed_gain.toFixed(2) + 'x'],
                ['Steering Center', cal.steering_center + '°'], ['Pan Center', cal.pan_center + '°'], ['Tilt Center', cal.tilt_center + '°'],
            ].map(([name, value]) => `<div class="sn-row"><span>${name}</span><span>${value}</span></div>`).join('');
            const box = document.getElementById('kiosk-sn-qr');
            box.textContent = '';
            if (!sn.text) return;
            // Drawn here, not by the library: whole screen pixels per module, and
            // the four modules of white around the code that readers ask for
            const qr = new QRCode(document.createElement('div'), {
                text: sn.text, width: 1, height: 1, correctLevel: QRCode.CorrectLevel.L,
            })._oQRCode;
            const count = qr.getModuleCount(), px = Math.floor(318 / (count + 8));
            const canvas = document.createElement('canvas'), g = canvas.getContext('2d');
            canvas.width = canvas.height = (count + 8) * px;
            g.fillStyle = '#fff';
            g.fillRect(0, 0, canvas.width, canvas.height);
            g.fillStyle = '#000';
            for (let row = 0; row < count; row++)
                for (let col = 0; col < count; col++)
                    if (qr.isDark(row, col)) g.fillRect((col + 4) * px, (row + 4) * px, px, px);
            box.appendChild(canvas);
        }
        
        document.getElementById('btn-toggle-pw').onclick = () => {
            passwordVisible = !passwordVisible;
            document.getElementById('password-value').textContent = 
                passwordVisible ? consolePassword : '••••••••';
            document.getElementById('btn-toggle-pw').setAttribute(
                'aria-label', passwordVisible ? 'Hide password' : 'Show password');
        };
        
        // ─────────────────────────────────────────────────────────────────────
        // Calibration
        // ─────────────────────────────────────────────────────────────────────
        let calibrationData = {
            steering_center: 0,
            pan_center: 0,
            tilt_center: 0,
            reverse_direction: false,
            speed_gain: 1.0
        };
        
        async function loadCalibration() {
            try {
                const res = await fetch('/kiosk/calibration');
                if (res.ok) {
                    const data = await res.json();
                    if (data.success) {
                        calibrationData = data;
                        updateCalibrationUI();
                    }
                }
            } catch (e) {
                console.error('Failed to load calibration:', e);
            }
        }

        // Real-time sync via SSE: when any client changes calibration,
        // every other tab receives the update within ~100ms.
        function startCalibrationStream() {
            openStream('/kiosk/calibration?stream=true', (e) => {
                try {
                    const d = JSON.parse(e.data);
                    if (d && d.success) {
                        calibrationData = d;
                        updateCalibrationUI();
                        if (document.getElementById('settab-sn').classList.contains('active')) loadSerial();
                    }
                } catch {}
            });
        }
        
        function updateCalibrationUI() {
            document.getElementById('cal-steering').textContent = `${calibrationData.steering_center}°`;
            document.getElementById('cal-pan').textContent = `${calibrationData.pan_center}°`;
            document.getElementById('cal-tilt').textContent = `${calibrationData.tilt_center}°`;
            
            // Reverse Direction
            document.getElementById('cal-reverse').checked = calibrationData.reverse_direction;
            // Speed Gain
            document.getElementById('cal-speed-gain').textContent = `${(calibrationData.speed_gain || 1.0).toFixed(2)}x`;
        }
        
        async function adjustCenter(channel, delta) {
            const key = `${channel}_center`;
            const newValue = Math.max(-15, Math.min(15, calibrationData[key] + delta));
            
            try {
                const res = await fetch('/kiosk/calibration/center', {
                    method: 'POST',
                    headers: {'Content-Type': 'application/json'},
                    body: JSON.stringify({channel: channel, center_value: newValue})
                });
                if (res.ok) {
                    calibrationData[key] = newValue;
                    updateCalibrationUI();
                } else {
                    const err = await res.json();
                    showToast(err.detail || 'Failed', true);
                }
            } catch (e) {
                showToast('Error: ' + e.message, true);
            }
        }
        
        async function toggleReverse() {
            const newValue = document.getElementById('cal-reverse').checked;
            
            try {
                const res = await fetch('/kiosk/calibration/reverse', {
                    method: 'POST',
                    headers: {'Content-Type': 'application/json'},
                    body: JSON.stringify({reverse_direction: newValue})
                });
                if (res.ok) {
                    calibrationData.reverse_direction = newValue;
                } else {
                    const err = await res.json();
                    showToast(err.detail || 'Failed', true);
                    document.getElementById('cal-reverse').checked = !newValue;
                }
            } catch (e) {
                showToast('Error: ' + e.message, true);
                document.getElementById('cal-reverse').checked = !newValue;
            }
        }

        async function adjustSpeedGain(delta) {
            // 0.5 ~ 2.0 (the web server's and the driver's range); a stored value outside it
            // steps straight back into the range
            const newValue = Math.round(Math.max(0.5, Math.min(2.0, (calibrationData.speed_gain || 1.0) + delta)) * 100) / 100;
            try {
                const res = await fetch('/kiosk/calibration/speed_gain', {
                    method: 'POST',
                    headers: {'Content-Type': 'application/json'},
                    body: JSON.stringify({speed_gain: newValue})
                });
                if (res.ok) {
                    calibrationData.speed_gain = newValue;
                    updateCalibrationUI();
                } else {
                    const err = await res.json();
                    showToast(err.detail || 'Failed', true);
                }
            } catch (e) {
                showToast('Error: ' + e.message, true);
            }
        }

        // Init
        loadApInfo();
        loadNetworkInfo();
        loadInternetStatus();
        loadPassword();
        loadCalibration();
        startCalibrationStream();
        startBatteryMonitor();
        renderKeyboard();

        // Hide boot splash overlay once UI has had a moment to render.
        // Browser keeps the splash visible across chromium's first-paint gap
        // so the host-side feh splash transitions seamlessly into this one.
        requestAnimationFrame(() => {
            requestAnimationFrame(() => {
                setTimeout(() => {
                    const s = document.getElementById('boot-splash');
                    if (s) {
                        s.classList.add('hidden');
                        setTimeout(() => s.remove(), 400);
                    }
                }, 400);
            });
        });
        
        // ─────────────────────────────────────────────────────────────────────
        // Battery Monitor
        // ─────────────────────────────────────────────────────────────────────
        function startBatteryMonitor() {
            updateBattery();
            setInterval(updateBattery, 5000);  // Update every 5 seconds
        }
        
        async function updateBattery() {
            try {
                const res = await fetch('/battery');
                if (!res.ok) return;
                const data = await res.json();
                
                const voltage = data.voltage || 0;
                const percent = (data.percentage != null) ? data.percentage : 0;
                
                // Update icon
                const icon = document.getElementById('battery-icon');
                if (data.charging) {
                    icon.textContent = '';
                } else if (percent > 60) {
                    icon.textContent = '';
                } else if (percent > 20) {
                    icon.textContent = '';
                } else {
                    icon.textContent = '';
                }
                
                // Show percent / voltage
                document.getElementById('battery-percent').textContent = percent + '%';
                document.getElementById('battery-volt').textContent = voltage.toFixed(1) + 'V';
                
                // Update gauge bar
                const fill = document.getElementById('battery-fill');
                fill.style.width = percent + '%';
                fill.classList.remove('high', 'medium', 'low');
                if (percent > 60) {
                    fill.classList.add('high');
                } else if (percent > 20) {
                    fill.classList.add('medium');
                } else {
                    fill.classList.add('low');
                }
            } catch (e) {
                // ignore
            }
        }
        
        // Touch/Mouse cursor handling
        let lastTouchTime = 0;
        document.addEventListener('touchstart', () => {
            lastTouchTime = Date.now();
            document.body.classList.add('touch-mode');
        }, {passive: true});
        document.addEventListener('mousemove', () => {
            if (Date.now() - lastTouchTime > 500) {
                document.body.classList.remove('touch-mode');
            }
        });

        // ─────────────────────────────────────────────────────────────────────
        // Change Console Password (kiosk)
        // ─────────────────────────────────────────────────────────────────────
        let kioskMode = 'real';
        (async function detectMode() {
            try {
                const r = await fetch('/info');
                const d = await r.json();
                kioskMode = d.mode || 'real';
                if (kioskMode === 'sim') {
                    document.title = 'PHYSICAR CONSOLE (SIM)';
                    const btn = document.getElementById('btn-pw-change');
                    if (btn) {
                        btn.disabled = true;
                        btn.textContent = 'Not supported in simulation mode';
                    }
                    const resetBtn = document.getElementById('btn-pw-reset');
                    if (resetBtn) {
                        resetBtn.disabled = true;
                        resetBtn.textContent = 'Not supported in simulation mode';
                    }
                }
            } catch {}
        })();

        let kioskPwVisible = false;
        function toggleKioskPwVisible() {
            kioskPwVisible = !kioskPwVisible;
            const input = document.getElementById('kiosk-pw-new');
            if (input) input.type = kioskPwVisible ? 'text' : 'password';
        }
        function kioskPwFocus(input) {
            // Track for the on-screen keyboard.
            activeKbTarget = input;
        }
        function kioskPwSanitize(input) {
            // Strip any character outside ASCII printable, no-space (0x21..0x7E).
            // Mirrors the backend rule in routers/auth.py:change_password.
            const before = input.value;
            const cleaned = before.replace(/[^\x21-\x7E]/g, '');
            if (cleaned !== before) {
                const removed = before.length - cleaned.length;
                const pos = Math.max(0, (input.selectionStart || 0) - removed);
                input.value = cleaned;
                try { input.setSelectionRange(pos, pos); } catch {}
            }
            refreshKioskPwUi();
        }

        // Returns {ok, message}.  Mirrors backend validation exactly.
        function validateKioskPw(pw) {
            if (!pw) return { ok: false, message: 'Enter a new password.' };
            if (pw.length < 8 || pw.length > 63) {
                return { ok: false, message: 'Password must be 8–63 characters.' };
            }
            if (/\s/.test(pw)) {
                return { ok: false, message: 'Password cannot contain spaces.' };
            }
            if (!/^[\x21-\x7E]+$/.test(pw)) {
                return { ok: false, message: 'Password contains invalid characters.' };
            }
            return { ok: true, message: '' };
        }

        function refreshKioskPwUi() {
            const input = document.getElementById('kiosk-pw-new');
            const btn = document.getElementById('btn-pw-change');
            const status = document.getElementById('kiosk-pw-status');
            if (!input) return;
            const isSim = kioskMode === 'sim';
            const v = validateKioskPw(input.value);
            if (status) {
                if (!input.value) {
                    status.textContent = '';
                    status.className = 'status-msg';
                } else if (!v.ok) {
                    status.textContent = v.message;
                    status.className = 'status-msg err';
                } else {
                    status.textContent = '';
                    status.className = 'status-msg';
                }
            }
            if (btn && !isSim) btn.disabled = !v.ok;
        }

        function openPasswordModal() {
            if (kioskMode === 'sim') {
                if (typeof showToast === 'function') showToast('Not supported in simulation mode', true);
                return;
            }
            const input = document.getElementById('kiosk-pw-new');
            const status = document.getElementById('kiosk-pw-status');
            const btn = document.getElementById('btn-pw-change');
            if (input) { input.value = ''; input.type = 'password'; }
            kioskPwVisible = false;
            if (status) { status.textContent = ''; status.className = 'status-msg'; }
            if (btn) btn.disabled = true;  // empty input → invalid → disabled
            document.getElementById('password-modal').classList.add('active');
            renderKeyboard();
            if (input) {
                input.focus();
                activeKbTarget = input;
            }
            refreshKioskPwUi();
        }
        function closePasswordModal() {
            document.getElementById('password-modal').classList.remove('active');
        }

        async function changeConsolePassword() {
            if (kioskMode === 'sim') {
                if (typeof showToast === 'function') showToast('Not supported in simulation mode', true);
                return;
            }
            const np = document.getElementById('kiosk-pw-new').value;
            const status = document.getElementById('kiosk-pw-status');
            const btn = document.getElementById('btn-pw-change');
            function setMsg(msg, kind) {
                status.textContent = msg || '';
                status.className = 'status-msg' + (msg ? ' ' + (kind || '') : '');
            }
            const v = validateKioskPw(np);
            if (!v.ok) { setMsg(v.message, 'err'); return; }
            if (!await confirmModal('This will reboot the robot. Continue?')) return;
            btn.disabled = true;
            setMsg('Saving and rebooting…', 'info');
            try {
                const res = await fetch('/auth/password', {
                    method: 'POST',
                    headers: { 'Content-Type': 'application/json' },
                    body: JSON.stringify({ new_password: np }),
                });
                const d = await res.json().catch(() => ({}));
                if (!res.ok) {
                    setMsg(d.detail || 'Failed to change password.', 'err');
                    btn.disabled = false;
                    return;
                }
                setMsg('Password changed. Robot is rebooting…', 'ok');
            } catch (e) {
                setMsg('Network error: ' + e.message, 'err');
                btn.disabled = false;
            }
        }
        async function resetConsolePassword() {
            if (kioskMode === 'sim') {
                if (typeof showToast === 'function') showToast('Not supported in simulation mode', true);
                return;
            }
            if (!await confirmModal('Reset the console password to its default and reboot now?\nAll active sessions will be logged out.')) return;
            const btn = document.getElementById('btn-pw-reset');
            if (btn) btn.disabled = true;
            if (typeof showToast === 'function') showToast('Resetting password and rebooting…');
            try {
                const res = await fetch('/auth/password', { method: 'DELETE' });
                const d = await res.json().catch(() => ({}));
                if (!res.ok) {
                    if (typeof showToast === 'function') showToast(d.detail || 'Failed to reset password.', true);
                    if (btn) btn.disabled = false;
                    return;
                }
                if (typeof showToast === 'function') showToast('Password reset. Rebooting…');
            } catch (e) {
                if (typeof showToast === 'function') showToast('Network error: ' + e.message, true);
                if (btn) btn.disabled = false;
            }
        }

        // Expose for inline onclick
        window.changeConsolePassword = changeConsolePassword;
        window.resetConsolePassword = resetConsolePassword;
        window.toggleKioskPwVisible = toggleKioskPwVisible;
        window.kioskPwFocus = kioskPwFocus;
        window.kioskPwSanitize = kioskPwSanitize;
        window.openPasswordModal = openPasswordModal;
        window.closePasswordModal = closePasswordModal;        // ─────────────────────────────────────────────────────────────────────
        // Bluetooth tab (touchscreen variant)
        // Main tab: connected devices only + Manage button.
        // Manage popup: paired list + scan list (mirrors WiFi popup pattern).
        // ─────────────────────────────────────────────────────────────────────
        let btScanning = false;
        let btBusy = false;
        let btLastScan = [];
        let btPairedList = [];
        let btManageOpen = false;
        let _btScanInterval = null;
        let _btFound = [];          // devices in the Add Device window, in the order of the rows
        const _btPairedPages = listPages(document.getElementById('bt-paired-pages'), 5, btRenderPaired);
        const _btFoundPages = listPages(document.getElementById('bt-found-pages'), 6, btRenderManage);

        function btIcon(d) {
            const i = (d.icon || '').toLowerCase();
            if (i.includes('audio') || i.includes('headset') || i.includes('headphone')) return '🎧';
            if (i.includes('input-keyboard')) return '⌨️';
            if (i.includes('input-mouse')) return '🖱️';
            if (i.includes('input-gaming') || i.includes('gamepad')) return '🎮';
            if (i.includes('phone')) return '📱';
            if (i.includes('computer')) return '💻';
            return '🔵';
        }

        function btEsc(s) {
            const d = document.createElement('div'); d.textContent = s; return d.innerHTML;
        }

        // Row used in the main BT panel: paired devices, action by connection state.
        function btMainRow(d) {
            const tag = d.connected
                ? '<span class="bt-tag ok">Connected</span>'
                : '<span class="bt-tag muted">Not connected</span>';
            const action = d.connected
                ? `<button class="bt-act" data-act="disconnect" data-mac="${btEsc(d.mac)}">Disconnect</button>`
                : `<button class="bt-act danger" data-act="remove" data-mac="${btEsc(d.mac)}">Forget</button>`;
            const rowCls = d.connected ? 'bt-item' : 'bt-item bt-item-offline';
            const name = btEsc(d.name || d.mac);
            return `<div class="${rowCls}">
                <span class="bt-icon">${btIcon(d)}</span>
                <span class="bt-name">${name}${tag}</span>
                <span class="bt-actions">${action}</span>
            </div>`;
        }

        // Row used in the Add Device modal: scan results only.
        function btDeviceRow(d) {
            const name = btEsc(d.name || d.mac);
            return `<div class="bt-item${d.gone ? ' gone' : ''}">
                <span class="bt-icon">${btIcon(d)}</span>
                <span class="bt-name">${name}</span>
                <span class="bt-actions">
                    <button class="bt-act primary" data-act="pair" data-mac="${btEsc(d.mac)}">Pair</button>
                </span>
            </div>`;
        }

        function btApplyStatus(s) {
            // Status element removed from UI; kept as no-op.
            void s;
        }

        // Main BT tab: show all paired devices (connected first when the tab is opened).
        function btApplyPaired(list) {
            btPairedList = keepPlaces(btPairedList, (list || []).filter(d => d.paired), 'mac',
                (a, b) => b.connected - a.connected).filter(d => !d.gone);
            btRenderPaired();
            if (btManageOpen) btRenderManage();
        }

        function btRenderPaired() {
            btSetRows('bt-paired-main', _btPairedPages.of(btPairedList).map(btMainRow).join('')
                || '<div class="bt-empty">No paired devices</div>');
        }

        // Opened or asked for anew: sorted again, from the first page.
        function btPairedAnew() {
            btPairedList = [];
            _btPairedPages.first();
            return btRefresh();
        }

        // Rows that are the same stay as they are: one may be under a finger.
        function btSetRows(id, html) {
            const c = document.getElementById(id);
            if (c._rows === html) return;
            c._rows = html;
            c.innerHTML = html;
            btBindActions(c);
        }

        function btRenderManage() {
            // Never rebuild the list while an action is in flight: the rebuild
            // replaces the disabled in-progress button with a fresh enabled
            // one, inviting a double Pair mid-pairing.
            if (btBusy) return;
            const macs = new Set(btPairedList.map(d => d.mac));
            _btFound = keepPlaces(_btFound, btLastScan, 'mac', (a, b) => (b.rssi ?? -200) - (a.rssi ?? -200)).filter(d => !macs.has(d.mac));
            btSetRows('bt-scan-list', _btFoundPages.of(_btFound).map(btDeviceRow).join('')
                || '<div class="bt-empty">' + (btScanning ? 'Scanning…' : 'No new devices') + '</div>');
        }

        function btFoundAnew() {
            _btFound = [];
            _btFoundPages.first();
            btRenderManage();
            btScan();
        }

        function btBindActions(container) {
            container.querySelectorAll('.bt-act').forEach(b => {
                b.onclick = () => btAction(b.dataset.act, b.dataset.mac, b);
            });
        }

        async function btAction(act, mac, btn) {
            if (btBusy) return;
            if (act === 'remove' &&
                !(await confirmModal('Forget this bluetooth device?', { okText: 'Forget' }))) return;
            btBusy = true;
            const orig = btn.textContent;
            btn.disabled = true;
            btn.textContent = ({ pair: 'Pairing…', remove: 'Removing…',
                                 disconnect: 'Disconnecting…' })[act] || '…';
            // One radio, one action — freeze every BT button (scan list AND
            // paired list) so a second pair/remove can't start mid-action.
            document.querySelectorAll('.bt-act, #bt-found-pages button').forEach(b => { b.disabled = true; });
            try {
                const res = await fetch('/network/bluetooth/' + act, {
                    method: 'POST',
                    headers: { 'Content-Type': 'application/json' },
                    body: JSON.stringify({ mac }),
                });
                if (!res.ok) {
                    const d = await res.json().catch(() => ({}));
                    showToast(act + ' failed: ' + (d.detail || res.status), 'error');
                } else {
                    showToast({ pair: 'Paired & connected', disconnect: 'Disconnected', remove: 'Device forgotten' }[act], 'success');
                    // Pairing done — close the scan modal instead of leaving
                    // the user staring at a stale device list.
                    if (act === 'pair') btCloseManage();
                }
            } catch (e) {
                showToast('Network error: ' + e.message, 'error');
            } finally {
                btBusy = false;
                btn.textContent = orig;
                document.querySelectorAll('.bt-act').forEach(b => { b.disabled = false; });
                btRefresh();
                if (btManageOpen) btRenderManage();
            }
        }

        async function btRefresh() {
            try {
                const [s, devs] = await Promise.all([
                    fetch('/network/bluetooth/status').then(r => r.ok ? r.json() : null),
                    fetch('/network/bluetooth/devices').then(r => r.ok ? r.json() : []),
                ]);
                btApplyStatus(s);
                btApplyPaired(devs);
            } catch {}
        }

        async function btScan() {
            if (btScanning) return;
            btScanning = true;
            const btn = document.getElementById('bt-rescan');
            if (btn) btn.classList.add('spinning');
            if (btManageOpen) btRenderManage();
            try {
                // 15 s: a classic (BR/EDR) pad such as the DualShock answers the
                // inquiry only after ~13 s; the server enforces the same floor.
                const res = await fetch('/network/bluetooth/scan?seconds=15');
                if (res.ok) btLastScan = await res.json();
            } catch (e) { /* keep prior list */ }
            finally {
                btScanning = false;
                if (btn) btn.classList.remove('spinning');
                if (btManageOpen) btRenderManage();
                btRefresh();
            }
        }

        function btOpenManage() {
            btManageOpen = true;
            const ov = document.getElementById('bt-manage-popup');
            if (ov) ov.classList.add('active');
            btFoundAnew();
            if (_btScanInterval) clearInterval(_btScanInterval);
            _btScanInterval = setInterval(() => { if (btManageOpen && !btScanning && !btBusy) btScan(); }, 12000);
        }

        function btCloseManage() {
            btManageOpen = false;
            const ov = document.getElementById('bt-manage-popup');
            if (ov) ov.classList.remove('active');
            if (_btScanInterval) { clearInterval(_btScanInterval); _btScanInterval = null; }
        }

        window.btFoundAnew = btFoundAnew;
        window.btRefresh = btRefresh;
        window.btOpenManage = btOpenManage;
        window.btCloseManage = btCloseManage;
