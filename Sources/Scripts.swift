import Foundation

/// Clean-room injected scripts, written from the behaviour spec in
/// FEATURES.md (theme sync section 1.9, auto-approve section 1.8).
enum InjectedScripts {
    /// Sets the page theme: updates the `theme` cookie on .muse.ai
    /// (preserving other JSON fields, changing only `mode`), toggles the
    /// dark/light class on <html> and sets CSS color-scheme. No reload.
    static func themeScript(dark: Bool) -> String {
        let mode = dark ? "dark" : "light"
        return """
        (function () {
          var mode = "\(mode)";
          try {
            var root = document.documentElement;
            root.classList.toggle("dark", mode === "dark");
            root.classList.toggle("light", mode === "light");
            root.style.colorScheme = mode;
          } catch (e) {}
          try {
            if (/(^|\\.)muse\\.ai$/i.test(location.hostname)) {
              var raw = null;
              var parts = document.cookie ? document.cookie.split(";") : [];
              for (var i = 0; i < parts.length; i++) {
                var pair = parts[i].trim();
                if (pair.indexOf("theme=") === 0) { raw = pair.substring(6); break; }
              }
              var value = {};
              if (raw) {
                try { value = JSON.parse(decodeURIComponent(raw)) || {}; } catch (e) { value = {}; }
                if (typeof value !== "object" || value === null) value = {};
              }
              value.mode = mode;
              var encoded = encodeURIComponent(JSON.stringify(value));
              document.cookie = "theme=" + encoded +
                "; domain=.muse.ai; path=/; max-age=31536000; SameSite=Lax; Secure";
            }
          } catch (e) {}
        })();
        """
    }

    /// Auto-approve L1: watches the current page for Muse permission
    /// approval cards and taps allow-type buttons. Behaviour rules:
    /// priority permanent-allow > allow-with-menu > direct allow >
    /// allow-once (after a 3s grace period) > banner review entry;
    /// deny-type buttons are never tapped; record/history areas are
    /// untouched; every candidate is re-checked right before tapping;
    /// at most one tap per second and three attempts per element;
    /// paused while the document is hidden.
    static let autoApproveStartScript = """
    (function () {
      if (!/(^|\\.)muse\\.ai$/i.test(location.hostname)) return;
      if (window.__mlAutoApprove && window.__mlAutoApprove.running) return;

      var state = {
        running: true,
        observer: null,
        timer: null,
        debounce: null,
        lastTapAt: 0,
        attempts: new WeakMap(),
        firstSeen: new WeakMap()
      };
      window.__mlAutoApprove = state;

      var DENY = /(deny|reject|decline|refuse|cancel|拒绝|不允许|取消|否决)/i;
      var PERMANENT = /(always allow|allow always|permanent|remember|永久允许|始终允许|总是允许|一直允许)/i;
      var ALLOW_ONCE = /(allow once|only once|just once|允许一次|仅一次|仅本次|只允许一次)/i;
      var ALLOW = /(allow|approve|grant|允许|批准|同意|确认允许)/i;
      var REVIEW = /(review|审核|查看请求|查看权限)/i;

      function labelOf(el) {
        var text = (el.innerText || el.textContent || "").trim();
        if (!text) text = (el.getAttribute("aria-label") || "").trim();
        return text.replace(/\\s+/g, " ");
      }

      function isVisible(el) {
        if (!el.isConnected) return false;
        var rects = el.getClientRects();
        if (!rects || rects.length === 0) return false;
        var style = window.getComputedStyle(el);
        return style.display !== "none" && style.visibility !== "hidden" && style.opacity !== "0";
      }

      function inRecordArea(el) {
        return !!el.closest('[data-testid*="history" i],[class*="history" i],[data-testid*="record" i]');
      }

      function categoryOf(el) {
        var label = labelOf(el);
        if (!label || label.length > 80) return 0;
        if (DENY.test(label)) return 0;
        if (PERMANENT.test(label)) return 1;
        var hasMenu = el.getAttribute("aria-haspopup") === "menu" ||
                      el.getAttribute("aria-haspopup") === "true";
        if (ALLOW.test(label) && !ALLOW_ONCE.test(label)) return hasMenu ? 2 : 3;
        if (ALLOW_ONCE.test(label)) return 4;
        if (REVIEW.test(label)) return 5;
        return 0;
      }

      function candidates() {
        var nodes = document.querySelectorAll('button, [role="button"], [role="menuitem"]');
        var result = [];
        for (var i = 0; i < nodes.length; i++) {
          var el = nodes[i];
          if (el.disabled || el.getAttribute("aria-disabled") === "true") continue;
          if (!isVisible(el) || inRecordArea(el)) continue;
          var category = categoryOf(el);
          if (category > 0) result.push({ el: el, category: category });
        }
        result.sort(function (a, b) { return a.category - b.category; });
        return result;
      }

      function tap(el) {
        var now = Date.now();
        if (now - state.lastTapAt < 1000) return false;
        var attempts = state.attempts.get(el) || 0;
        if (attempts >= 3) return false;
        // Re-check right before tapping.
        if (!isVisible(el) || categoryOf(el) === 0) return false;
        state.attempts.set(el, attempts + 1);
        state.lastTapAt = now;
        el.click();
        return true;
      }

      function scan() {
        if (!state.running || document.hidden) return;
        var list = candidates();
        var now = Date.now();
        for (var i = 0; i < list.length; i++) {
          var item = list[i];
          if (item.category === 4) {
            // Allow-once only after a grace period, so a better option
            // (permanent/menu) has a chance to appear first.
            var seen = state.firstSeen.get(item.el);
            if (!seen) { state.firstSeen.set(item.el, now); continue; }
            if (now - seen < 3000) continue;
          }
          if (tap(item.el)) {
            // After opening a menu, rescan shortly for its items.
            setTimeout(scan, 450);
            return;
          }
        }
      }

      function schedule() {
        if (state.debounce) clearTimeout(state.debounce);
        state.debounce = setTimeout(scan, 500);
      }

      state.observer = new MutationObserver(schedule);
      state.observer.observe(document.documentElement, { childList: true, subtree: true });
      state.timer = setInterval(scan, 2000);
      scan();
    })();
    """

    static let autoApproveStopScript = """
    (function () {
      var state = window.__mlAutoApprove;
      if (!state) return;
      state.running = false;
      if (state.observer) state.observer.disconnect();
      if (state.timer) clearInterval(state.timer);
      if (state.debounce) clearTimeout(state.debounce);
      window.__mlAutoApprove = null;
    })();
    """
}
