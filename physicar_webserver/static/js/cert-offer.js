// Offers the certificate this browser carries from physicar.ai to the robot, once per load of
// the workbench page and in the background (nginx adds this script to that page).
//
// A browser that visited https://physicar.ai while online keeps the current certificate of
// real.physicar.ai in cookies that are sent to /network/cert-offer only. The request below has
// no body: the cookies are the offer. The robot installs the certificate only if it is genuine
// and newer than its own (physicar_webserver/cert_offer.py, physicar.sh install_offered_cert),
// so a robot that never sees the internet is renewed before its certificate expires. Nothing is
// shown, whatever the answer. static/internet.html makes the same call when the certificate has
// already expired.
(function () {
  'use strict';
  if (window.top !== window || location.hostname !== 'real.physicar.ai' || location.pathname !== '/') return;
  function json(r) { return r.ok ? r.json() : null; }
  // The robot took the certificate, so the cookie that lets this browser past the certificate
  // gate names the previous one. Renew it here the way /internet does (same rule, same cookie):
  // this tab then stays where it is instead of passing through /internet on its next request.
  function renewGateCookie() {
    return fetch('/auth/cert', { cache: 'no-store' }).then(json).then(function (info) {
      var from = info ? Date.parse(info.not_before) : NaN, to = info ? Date.parse(info.not_after) : NaN, now = Date.now();
      if (!info || !info.id || isNaN(from) || isNaN(to) || now < from || now >= to) return;
      document.cookie = 'physicar_cert=' + info.id + '; path=/; expires=' + new Date(to).toUTCString() + '; samesite=lax';
    });
  }
  function offer() {
    fetch('/network/cert-offer', { method: 'POST', cache: 'no-store' }).then(json)
      .then(function (answer) { if (answer && answer.installed) return renewGateCookie(); })
      .catch(function () {});
  }
  // After the page has loaded and settled: the workbench opens many connections at first.
  function later() { setTimeout(offer, 5000); }
  if (document.readyState === 'complete') later();
  else window.addEventListener('load', later);
})();
