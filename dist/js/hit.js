// Cookieless visit counter: one small request per page view, no cookies or storage.
(function () {
  try {
    if (navigator.webdriver || location.pathname.indexOf("/admin") === 0) return;
    // A campaign tag (?utm_source=kvr or ?ref=kvr) on links we place elsewhere is
    // reported as the referrer, so the stats show which listing brought the visit.
    var q = new URLSearchParams(location.search), src = (q.get("utm_source") || q.get("ref") || "").toLowerCase().replace(/[^a-z0-9._-]/g, "").slice(0, 40);
    var d = JSON.stringify({ p: location.pathname, r: src ? "https://" + src + ".utm/" : (document.referrer || "") });
    if (!(navigator.sendBeacon && navigator.sendBeacon("/api/hit", new Blob([d], { type: "text/plain" })))) {
      fetch("/api/hit", { method: "POST", body: d, keepalive: true });
    }
  } catch (e) {}
})();
