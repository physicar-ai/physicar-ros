// One workbench tab per browser, same as sim: the tab opened last takes over and the earlier
// one goes to /__moved. Web Locks + BroadcastChannel: only tabs of one browser on one address
// see each other. nginx adds this script to the workbench page (/) only.
(function () {
  'use strict';
  if (window.top !== window || location.pathname !== '/') return;
  if (!navigator.locks || !window.BroadcastChannel) return;
  var NAME = 'pc-real-wb';
  var bc = new BroadcastChannel(NAME);
  function hold() {
    bc.onmessage = function (e) { if (e && e.data === 'claim') location.replace('/__moved'); };
    return new Promise(function () {});   // never settles: the lock is held while the page lives
  }
  navigator.locks.request(NAME, { ifAvailable: true }, function (lock) {
    if (lock) return hold();
    bc.postMessage('claim');
    return navigator.locks.request(NAME, hold);
  });
})();
