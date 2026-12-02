// Site navigation: account link label, mobile menu, scroll reveal.
(function () {
  // Show "My plugins" instead of "Sign in" when a Supabase session is stored.
  var session = null;
  try {
    for (var i = 0; i < localStorage.length; i++) {
      var k = localStorage.key(i);
      if (/^sb-.*-auth-token$/.test(k)) {
        var a = document.getElementById("acct-link");
        if (a) a.textContent = "My plugins";
        try { session = JSON.parse(localStorage.getItem(k)); } catch (e2) {}
        break;
      }
    }
  } catch (e) {}

  // "Admin" link, only for accounts the database says are admins (public.is_admin()).
  // The check runs on the server with the signed-in user's token; the dashboard's data
  // is protected separately, so this link only controls what is shown.
  (function () {
    var acct = document.getElementById("acct-link");
    if (!acct || !session || !session.access_token || !session.user) return;
    function addLink() {
      if (document.getElementById("admin-link")) return;
      var l = document.createElement("a");
      l.href = "/admin/"; l.id = "admin-link"; l.className = "admin"; l.textContent = "Admin";
      if (location.pathname.indexOf("/admin") === 0) l.setAttribute("aria-current", "page");
      acct.parentNode.insertBefore(l, acct);
    }
    var key = "rba-admin", uid = session.user.id, cached = null;
    try { cached = JSON.parse(sessionStorage.getItem(key) || "null"); } catch (e) {}
    if (cached && cached.uid === uid) { if (cached.admin) addLink(); return; }
    if (session.expires_at && session.expires_at * 1000 < Date.now()) return;
    fetch("https://cmolzvodpvktkjgrfrtt.supabase.co/rest/v1/rpc/is_admin", {
      method: "POST",
      headers: { apikey: "sb_publishable_2AvUWy3rpblb4qEOgNutVw_4Gfx197l", Authorization: "Bearer " + session.access_token, "Content-Type": "application/json" },
      body: "{}"
    }).then(function (r) { return r.ok ? r.json() : false; }).then(function (isAdmin) {
      try { sessionStorage.setItem(key, JSON.stringify({ uid: uid, admin: isAdmin === true })); } catch (e) {}
      if (isAdmin === true) addLink();
    }).catch(function () {});
  })();

  var burger = document.querySelector(".burger");
  var menu = document.querySelector(".menu");
  if (burger && menu) {
    burger.addEventListener("click", function () {
      var open = menu.classList.toggle("open");
      burger.setAttribute("aria-expanded", open ? "true" : "false");
    });
    menu.addEventListener("click", function (e) {
      if (e.target.tagName === "A") { menu.classList.remove("open"); burger.setAttribute("aria-expanded", "false"); }
    });
  }

  // "Our Plugins" dropdown: click/keyboard toggle (hover opens it on desktop via CSS).
  var dd = document.querySelector(".dd"), ddBtn = document.querySelector(".dd-btn");
  if (dd && ddBtn) {
    ddBtn.addEventListener("click", function (e) {
      e.stopPropagation();
      var open = dd.classList.toggle("open");
      ddBtn.setAttribute("aria-expanded", open ? "true" : "false");
    });
    document.addEventListener("click", function (e) {
      if (!dd.contains(e.target)) { dd.classList.remove("open"); ddBtn.setAttribute("aria-expanded", "false"); }
    });
    document.addEventListener("keydown", function (e) {
      if (e.key === "Escape") { dd.classList.remove("open"); ddBtn.setAttribute("aria-expanded", "false"); ddBtn.blur(); }
    });
  }

  // Pro Partner Pack links open the announcement bar's peek panel.
  var peek = document.getElementById("peek");
  if (peek) {
    if (location.hash === "#peek") peek.open = true;
    document.addEventListener("click", function (e) {
      var l = e.target.closest && e.target.closest("[data-peek]");
      if (!l) return;
      e.preventDefault();
      peek.open = true;
      if (dd) dd.classList.remove("open");
      if (document.activeElement) document.activeElement.blur();
      window.scrollTo({ top: 0, behavior: "smooth" });
    });
  }

  // Launch countdown in the announcement bar (Pro Partner Pack + subscription).
  // Shows only the time left; after launch it is simply not shown.
  (function () {
    var LAUNCH = Date.UTC(2026, 11, 15, 12, 0, 0);
    var bar = document.querySelector("#peek summary .wrap");
    if (!bar || Date.now() >= LAUNCH) return;
    var el = document.createElement("span");
    el.className = "cd";
    el.setAttribute("role", "timer");
    var go = bar.querySelector(".go");
    bar.insertBefore(el, go || null);
    function pad(n) { return (n < 10 ? "0" : "") + n; }
    function seg(v, u) { return '<span class="n">' + v + '</span><span class="u">' + u + '</span>'; }
    var t;
    function tick() {
      var left = Math.floor((LAUNCH - Date.now()) / 1000);
      if (left <= 0) { clearInterval(t); el.remove(); return; }
      var d = Math.floor(left / 86400), h = Math.floor(left % 86400 / 3600),
          m = Math.floor(left % 3600 / 60), s = left % 60;
      el.innerHTML = '<span class="l">Launch in</span>' + (d ? seg(d, "d") : "") + seg(pad(h), "h") + seg(pad(m), "m") + seg(pad(s), "s");
      el.setAttribute("aria-label", "Launch in " + d + " days " + h + " hours " + m + " minutes");
    }
    tick();
    t = setInterval(tick, 1000);
  })();

  var items = document.querySelectorAll(".rv");
  if (!("IntersectionObserver" in window)) {
    for (var j = 0; j < items.length; j++) items[j].classList.add("in");
    return;
  }
  var io = new IntersectionObserver(function (entries) {
    entries.forEach(function (en) {
      if (en.isIntersecting) { en.target.classList.add("in"); io.unobserve(en.target); }
    });
  }, { rootMargin: "0px 0px -8% 0px" });
  for (var n = 0; n < items.length; n++) io.observe(items[n]);
})();
