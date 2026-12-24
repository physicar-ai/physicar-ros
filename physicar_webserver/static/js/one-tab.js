// One workbench tab per browser, same as sim: the tab opened last takes over and the earlier
// one goes to /__moved. It takes the lock away (steal) and the browser itself tells the tab that
// had it (AbortError), also one that is still loading. Only tabs of one browser on one address
// see each other. nginx adds this script to the workbench page (/) only.
(function () {
  'use strict';
  if (window.top !== window || location.pathname !== '/') return;
  if (!navigator.locks) return;
  navigator.locks.request('pc-real-wb', { steal: true }, function () {
    return new Promise(function () {});   // never settles: the lock is held while the page lives
  }).catch(function (e) { if (e.name === 'AbortError') location.replace('/__moved'); });
})();
