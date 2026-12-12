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

    // MARK: - Task probe (foreground only, clean-room)

    /// Installs a lightweight page probe: counts in-flight fetch /
    /// EventSource activity, notices send actions, and exposes a snapshot
    /// function the native task board polls while the app is foreground.
    /// It never blocks or alters requests; every hook is fail-open.
    static let taskProbeStartScript = """
    (function () {
      if (!/(^|\\.)muse\\.ai$/i.test(location.hostname)) return;
      if (window.__mlTaskProbe && window.__mlTaskProbe.running) return;
      var state = {
        running: true,
        inFlight: 0,
        eventSources: 0,
        lastActivityAt: Date.now(),
        lastSendAt: 0,
        observer: null,
        debounce: null,
        originalFetch: window.fetch,
        originalEventSource: window.EventSource
      };
      window.__mlTaskProbe = state;
      function touch() { state.lastActivityAt = Date.now(); }
      try {
        if (typeof state.originalFetch === "function") {
          window.fetch = function () {
            state.inFlight += 1;
            touch();
            var result;
            try {
              result = state.originalFetch.apply(this, arguments);
            } catch (e) {
              state.inFlight = Math.max(0, state.inFlight - 1);
              throw e;
            }
            if (result && typeof result.then === "function") {
              return result.then(function (value) {
                state.inFlight = Math.max(0, state.inFlight - 1);
                touch();
                return value;
              }, function (error) {
                state.inFlight = Math.max(0, state.inFlight - 1);
                touch();
                throw error;
              });
            }
            state.inFlight = Math.max(0, state.inFlight - 1);
            return result;
          };
        }
      } catch (e) {}
      try {
        if (typeof state.originalEventSource === "function") {
          var OriginalEventSource = state.originalEventSource;
          var WrappedEventSource = function (url, options) {
            var source = new OriginalEventSource(url, options);
            state.eventSources += 1;
            touch();
            var closed = false;
            function done() {
              if (closed) return;
              closed = true;
              state.eventSources = Math.max(0, state.eventSources - 1);
              touch();
            }
            try {
              source.addEventListener("message", touch);
              source.addEventListener("error", done);
              var originalClose = source.close.bind(source);
              source.close = function () { done(); return originalClose(); };
            } catch (e) {}
            return source;
          };
          WrappedEventSource.prototype = OriginalEventSource.prototype;
          WrappedEventSource.CONNECTING = OriginalEventSource.CONNECTING;
          WrappedEventSource.OPEN = OriginalEventSource.OPEN;
          WrappedEventSource.CLOSED = OriginalEventSource.CLOSED;
          window.EventSource = WrappedEventSource;
        }
      } catch (e) {}
      function labelOf(el) {
        if (!el) return "";
        var text = (el.innerText || el.textContent || "").trim();
        if (!text) text = (el.getAttribute && el.getAttribute("aria-label") || "").trim();
        return text.replace(/\\s+/g, " ");
      }
      function isVisible(el) {
        if (!el || !el.isConnected) return false;
        var rects = el.getClientRects();
        if (!rects || rects.length === 0) return false;
        var style = window.getComputedStyle(el);
        return style.display !== "none" && style.visibility !== "hidden" && style.opacity !== "0";
      }
      state.clickHandler = function (event) {
        try {
          var el = event.target && event.target.closest
            ? event.target.closest('button, [role="button"]') : null;
          if (el && /(send|发送)/i.test(labelOf(el))) {
            state.lastSendAt = Date.now();
            touch();
          }
        } catch (e) {}
      };
      state.keyHandler = function (event) {
        try {
          if (event.key !== "Enter" || event.shiftKey) return;
          var el = event.target;
          if (el && (el.tagName === "TEXTAREA" || el.isContentEditable)) {
            state.lastSendAt = Date.now();
            touch();
          }
        } catch (e) {}
      };
      document.addEventListener("click", state.clickHandler, true);
      document.addEventListener("keydown", state.keyHandler, true);
      try {
        state.observer = new MutationObserver(function () {
          if (state.debounce) clearTimeout(state.debounce);
          state.debounce = setTimeout(touch, 600);
        });
        state.observer.observe(document.documentElement, { childList: true, subtree: true });
      } catch (e) {}
      window.__mlTaskProbeSnapshot = function () {
        try {
          var buttons = document.querySelectorAll('button, [role="button"]');
          var waiting = false;
          var runningMarker = false;
          for (var i = 0; i < buttons.length; i++) {
            var button = buttons[i];
            if (!isVisible(button)) continue;
            var label = labelOf(button);
            if (/(allow|approve|deny|reject|review|允许|批准|拒绝|审核)/i.test(label) && label.length <= 80) {
              waiting = true;
            }
            if (/^(stop|停止|停止生成|stop generating)$/i.test(label)) {
              runningMarker = true;
            }
          }
          if (!runningMarker) {
            var busy = document.querySelector('[aria-busy="true"], [role="progressbar"]');
            if (busy && isVisible(busy)) runningMarker = true;
          }
          var composer = document.querySelector('textarea, [contenteditable="true"], [role="textbox"]');
          var status = "unknown";
          if (waiting) status = "waitingApproval";
          else if (runningMarker || state.inFlight > 0 || state.eventSources > 0) status = "running";
          else if (composer && isVisible(composer)) status = "idle";
          var summary = "";
          try {
            var messages = document.querySelectorAll('[data-message-item="true"], [data-testid*="message" i]');
            if (messages.length > 0) {
              summary = (messages[messages.length - 1].innerText || "").trim().replace(/\\s+/g, " ").substring(0, 160);
            }
          } catch (e) {}
          return JSON.stringify({
            status: status,
            title: document.title || "",
            url: location.href,
            summary: summary,
            lastActivityAt: state.lastActivityAt,
            lastSendAt: state.lastSendAt
          });
        } catch (e) {
          return JSON.stringify({ status: "unknown", title: document.title || "", url: location.href, summary: "" });
        }
      };
    })();
    """

    static let taskProbeStopScript = """
    (function () {
      var state = window.__mlTaskProbe;
      if (!state) return;
      state.running = false;
      try { if (state.observer) state.observer.disconnect(); } catch (e) {}
      try { if (state.debounce) clearTimeout(state.debounce); } catch (e) {}
      try { document.removeEventListener("click", state.clickHandler, true); } catch (e) {}
      try { document.removeEventListener("keydown", state.keyHandler, true); } catch (e) {}
      try { if (state.originalFetch) window.fetch = state.originalFetch; } catch (e) {}
      try { if (state.originalEventSource) window.EventSource = state.originalEventSource; } catch (e) {}
      window.__mlTaskProbe = null;
      window.__mlTaskProbeSnapshot = null;
    })();
    """

    static let taskProbeSnapshotScript = """
    (function () {
      try {
        if (typeof window.__mlTaskProbeSnapshot === "function") {
          return window.__mlTaskProbeSnapshot();
        }
      } catch (e) {}
      return null;
    })();
    """

    // MARK: - Conversation list scan (clean-room)

    /// Harvests conversation links visible in the page (sidebar/history)
    /// plus the current conversation, if any. Returns a JSON string.
    static let conversationScanScript = """
    (function () {
      var result = { threads: [], pageNotFound: false };
      try {
        var bodyText = document.body ? (document.body.innerText || "").substring(0, 4000) : "";
        result.pageNotFound = /(404|page not found|conversation not found|找不到|不存在|已删除)/i.test(bodyText);
        var pattern = /^\\/(thread|chat|conversation|c)\\/([A-Za-z0-9_-]{4,})/;
        var seen = {};
        function cleanTitle(text) {
          return (text || "").trim().replace(/\\s+/g, " ").substring(0, 120);
        }
        function addThread(url, title) {
          try {
            var parsed = new URL(url, location.href);
            if (!/(^|\\.)muse\\.ai$/i.test(parsed.hostname)) return;
            var match = parsed.pathname.match(pattern);
            if (!match) return;
            if (/^(new|create)$/i.test(match[2])) return;
            var key = parsed.origin + parsed.pathname;
            if (seen[key]) return;
            seen[key] = true;
            result.threads.push({
              title: cleanTitle(title) || match[2],
              url: parsed.origin + parsed.pathname
            });
          } catch (e) {}
        }
        addThread(location.href, document.title || "");
        var anchors = document.querySelectorAll("a[href]");
        for (var i = 0; i < anchors.length && result.threads.length < 25; i++) {
          var anchor = anchors[i];
          var title = anchor.innerText || anchor.getAttribute("aria-label") ||
                      anchor.getAttribute("title") || "";
          addThread(anchor.href, title);
        }
      } catch (e) {}
      return JSON.stringify(result);
    })();
    """

    // MARK: - Identity probe (clean-room)

    /// Detects the signed-in account's registered email / phone number
    /// so the UI can show it instead of the default account name.
    /// Page-side sources in priority order (native cookie scan and
    /// session-endpoint fetch run before this in WebViewStore):
    /// embedded page JSON (`__NEXT_DATA__` and other
    /// application/json scripts, identity-shaped keys only), full
    /// web-storage scan (conversation/draft keys excluded), visible
    /// text inside account-ish page areas, then a unique identity
    /// value in full-page visible text outside message containers.
    /// Returns a JSON string: {"identity": "...", "kind": "email|phone",
    /// "source": "..."} or "{}" when nothing trustworthy was found.
    /// Every step is bounded and fail-open.
    static let identityProbeScript = """
    (function () {
      function done(identity, kind, source) {
        return JSON.stringify({ identity: identity, kind: kind, source: source });
      }
      try {
        if (!/(^|\\.)muse\\.ai$/i.test(location.hostname)) return "{}";

        var EMAIL_FULL = /^[A-Za-z0-9._%+-]+@[A-Za-z0-9.-]+\\.[A-Za-z]{2,}$/;
        var EMAIL_SCAN = /[A-Za-z0-9._%+-]+@[A-Za-z0-9.-]+\\.[A-Za-z]{2,}/g;
        var BAD_LOCAL = {
          "noreply": 1, "no-reply": 1, "donotreply": 1, "do-not-reply": 1,
          "support": 1, "help": 1, "info": 1, "contact": 1, "hello": 1,
          "admin": 1, "postmaster": 1, "abuse": 1, "privacy": 1,
          "legal": 1, "security": 1, "notifications": 1,
          "notification": 1, "mailer-daemon": 1
        };
        var BAD_DOMAIN = /(^|\\.)(anthropic\\.com|meta\\.com|facebook\\.com|instagram\\.com|muse\\.ai|example\\.(com|org|net))$/i;

        function cleanEmail(value) {
          if (typeof value !== "string") return null;
          var text = value.trim();
          if (text.length < 5 || text.length > 128) return null;
          if (!EMAIL_FULL.test(text)) return null;
          var at = text.lastIndexOf("@");
          var local = text.substring(0, at);
          var domain = text.substring(at + 1).toLowerCase();
          if (BAD_LOCAL[local.toLowerCase()]) return null;
          if (BAD_DOMAIN.test(domain)) return null;
          if (domain.indexOf("example") !== -1) return null;
          return local + "@" + domain;
        }

        function cleanPhone(value) {
          if (typeof value !== "string") return null;
          var text = value.trim().replace(/[\\s().-]/g, "");
          if (/^(\\+86|86)?1[3-9]\\d{9}$/.test(text)) {
            return text.indexOf("+") === 0 ? text : text.replace(/^86(?=1[3-9])/, "+86");
          }
          if (/^\\+\\d{8,15}$/.test(text)) return text;
          return null;
        }

        function identityFromValue(value) {
          var email = cleanEmail(value);
          if (email) return { identity: email, kind: "email" };
          var phone = cleanPhone(value);
          if (phone) return { identity: phone, kind: "phone" };
          return null;
        }

        // Walk parsed JSON looking at identity-shaped keys only, so
        // conversation content embedded in the page is never harvested.
        var KEY_HINT = /^(e-?mail(_?address)?|mail|phone(_?number)?|mobile(_?number)?|telephone|tel|account|user_?name|login|identifier)$/i;
        function walkJSON(root) {
          var budget = 20000;
          var stack = [{ value: root, depth: 0 }];
          while (stack.length > 0 && budget > 0) {
            var item = stack.pop();
            budget -= 1;
            var value = item.value;
            if (!value || typeof value !== "object" || item.depth > 12) continue;
            if (Array.isArray(value)) {
              for (var i = value.length - 1; i >= 0; i--) {
                stack.push({ value: value[i], depth: item.depth + 1 });
              }
              continue;
            }
            var keys = Object.keys(value);
            for (var k = 0; k < keys.length; k++) {
              var key = keys[k];
              var child = value[key];
              if (typeof child === "string" && KEY_HINT.test(key)) {
                var found = identityFromValue(child);
                if (found) return found;
              }
              if (child && typeof child === "object") {
                stack.push({ value: child, depth: item.depth + 1 });
              }
            }
          }
          return null;
        }

        // 1) Embedded page JSON.
        try {
          var scripts = document.querySelectorAll(
            '#__NEXT_DATA__, script[type="application/json"]'
          );
          for (var s = 0; s < scripts.length && s < 10; s++) {
            var raw = scripts[s].textContent || "";
            if (!raw || raw.length > 2000000) continue;
            try {
              var hit = walkJSON(JSON.parse(raw));
              if (hit) return done(hit.identity, hit.kind, "embedded");
            } catch (e) {}
          }
        } catch (e) {}

        // 2) Web storage, full scan. Conversation/draft-shaped keys
        // are excluded so an email typed in chat is never harvested;
        // a whole-value email is distinctive enough on any other key,
        // a bare phone only on identity-hinted keys.
        var stores = [];
        try { stores.push(window.localStorage); } catch (e) {}
        try { stores.push(window.sessionStorage); } catch (e) {}
        var BAD_KEY = /(chat|thread|message|draft|compose|conversation|prompt|history|search|cache|analytics|telemetry|transcript)/i;
        var HINT_KEY = /(user|account|profile|auth|session|identity|viewer|current|email|phone|mobile|login)/i;
        for (var t = 0; t < stores.length; t++) {
          try {
            var store = stores[t];
            if (!store) continue;
            var count = Math.min(store.length || 0, 300);
            for (var i = 0; i < count; i++) {
              var key = store.key(i);
              if (!key || BAD_KEY.test(key)) continue;
              var value = store.getItem(key);
              if (!value || value.length > 200000) continue;
              var directEmail = cleanEmail(value);
              if (directEmail) return done(directEmail, "email", "storage");
              if (HINT_KEY.test(key)) {
                var directPhone = cleanPhone(value);
                if (directPhone) return done(directPhone, "phone", "storage");
              }
              try {
                var hit2 = walkJSON(JSON.parse(value));
                if (hit2) return done(hit2.identity, hit2.kind, "storage");
              } catch (e) {}
            }
          } catch (e) {}
        }

        // 3) Visible text in account-ish areas only (header, nav,
        // menus, dialogs, profile/settings regions). The conversation
        // body is never scanned, so an email mentioned in chat cannot
        // be mistaken for the account identity.
        var areas = [];
        try {
          var nodes = document.querySelectorAll(
            'header, nav, aside, [role="navigation"], [role="menu"], ' +
            '[role="dialog"], [role="banner"], ' +
            '[data-testid*="account" i], [data-testid*="profile" i], ' +
            '[data-testid*="user" i], [data-testid*="settings" i], ' +
            '[class*="account" i], [class*="profile" i], ' +
            '[class*="user-menu" i], [class*="usermenu" i], ' +
            '[class*="sidebar" i], [class*="drawer" i]'
          );
          var seenAreas = new Set();
          for (var a = 0; a < nodes.length && areas.length < 60; a++) {
            var node = nodes[a];
            if (seenAreas.has(node)) continue;
            seenAreas.add(node);
            if (node.closest('[data-message-item], [data-testid*="message" i]')) continue;
            areas.push(node);
          }
        } catch (e) {}

        var emailCounts = {};
        var emailOrder = [];
        var phoneCounts = {};
        var phoneOrder = [];
        var scanned = 0;
        function tally(map, order, value) {
          if (!map[value]) { map[value] = 0; order.push(value); }
          map[value] += 1;
        }
        function scanText(text) {
          if (!text || scanned > 30000) return;
          scanned += text.length;
          var emails = text.match(EMAIL_SCAN) || [];
          for (var i = 0; i < emails.length; i++) {
            var email = cleanEmail(emails[i]);
            if (email) tally(emailCounts, emailOrder, email);
          }
          var phonePattern = /(?:\\+86[\\s-]?|86[\\s-]?)?1[3-9]\\d(?:[\\s-]?\\d){8}|\\+\\d{1,3}[\\s-]?\\(?\\d{2,4}\\)?(?:[\\s-]?\\d{3,4}){2,3}/g;
          var match;
          while ((match = phonePattern.exec(text)) !== null) {
            var before = match.index > 0 ? text.charAt(match.index - 1) : "";
            var after = text.charAt(match.index + match[0].length) || "";
            if (/\\d/.test(before) || /\\d/.test(after)) continue;
            var phone = cleanPhone(match[0]);
            if (phone) tally(phoneCounts, phoneOrder, phone);
          }
        }
        for (var b = 0; b < areas.length; b++) {
          try {
            var area = areas[b];
            scanText((area.innerText || "").substring(0, 8000));
            var labelled = area.querySelectorAll("[aria-label], [title], a[href^='mailto:']");
            for (var c = 0; c < labelled.length && c < 80; c++) {
              var el = labelled[c];
              scanText(el.getAttribute("aria-label") || "");
              scanText(el.getAttribute("title") || "");
              var href = el.getAttribute("href") || "";
              if (href.indexOf("mailto:") === 0) {
                scanText(decodeURIComponent(href.substring(7).split("?")[0]));
              }
            }
          } catch (e) {}
        }
        function mostFrequent(map, order) {
          var best = null;
          for (var i = 0; i < order.length; i++) {
            if (!best || map[order[i]] > map[best]) best = order[i];
          }
          return best;
        }
        var bestEmail = mostFrequent(emailCounts, emailOrder);
        if (bestEmail) return done(bestEmail, "email", "dom");
        var bestPhone = mostFrequent(phoneCounts, phoneOrder);
        if (bestPhone) return done(bestPhone, "phone", "dom");

        // 4) Full-page visible text, last resort. Message containers,
        // editors and form fields are skipped; an identity is only
        // adopted when exactly one distinct value exists outside
        // those areas, so chat content cannot win by frequency.
        try {
          var fullEmails = {};
          var fullEmailOrder = [];
          var fullPhones = {};
          var fullPhoneOrder = [];
          var walker = document.createTreeWalker(
            document.body, NodeFilter.SHOW_TEXT, null
          );
          var nodeCount = 0;
          var charCount = 0;
          var textNode;
          while ((textNode = walker.nextNode()) !== null) {
            nodeCount += 1;
            if (nodeCount > 4000 || charCount > 60000) break;
            var parent = textNode.parentElement;
            if (!parent) continue;
            var tag = parent.tagName;
            if (tag === "SCRIPT" || tag === "STYLE" || tag === "TEXTAREA"
                || tag === "INPUT" || tag === "NOSCRIPT") continue;
            if (parent.closest(
              '[data-message-item], [data-testid*="message" i], ' +
              '[contenteditable="true"], [role="log"], article'
            )) continue;
            var text = textNode.nodeValue || "";
            if (!text.trim()) continue;
            charCount += text.length;
            var found = text.match(EMAIL_SCAN) || [];
            for (var f = 0; f < found.length; f++) {
              var cleaned = cleanEmail(found[f]);
              if (cleaned) tally(fullEmails, fullEmailOrder, cleaned);
            }
            var phoneScan = /(?:\\+86[\\s-]?|86[\\s-]?)?1[3-9]\\d(?:[\\s-]?\\d){8}/g;
            var pm;
            while ((pm = phoneScan.exec(text)) !== null) {
              var b = pm.index > 0 ? text.charAt(pm.index - 1) : "";
              var a = text.charAt(pm.index + pm[0].length) || "";
              if (/\\d/.test(b) || /\\d/.test(a)) continue;
              var cleanedPhone = cleanPhone(pm[0]);
              if (cleanedPhone) tally(fullPhones, fullPhoneOrder, cleanedPhone);
            }
          }
          if (fullEmailOrder.length === 1) {
            return done(fullEmailOrder[0], "email", "dom-full");
          }
          if (fullPhoneOrder.length === 1) {
            return done(fullPhoneOrder[0], "phone", "dom-full");
          }
        } catch (e) {}
      } catch (e) {}
      return "{}";
    })();
    """

    /// Same-origin session/account endpoints, tried in page context
    /// (cookies ride along) when cookie/embedded/storage/DOM probes
    /// miss. GET only, one round, short per-request timeout, silent
    /// failure. Async body for callAsyncJavaScript; returns the same
    /// JSON string shape as identityProbeScript.
    static let identityFetchProbeScript = """
    if (!/(^|\\.)muse\\.ai$/i.test(location.hostname)) return "{}";
    var EMAIL_FULL = /^[A-Za-z0-9._%+-]+@[A-Za-z0-9.-]+\\.[A-Za-z]{2,}$/;
    var BAD_LOCAL = {
      "noreply": 1, "no-reply": 1, "donotreply": 1, "do-not-reply": 1,
      "support": 1, "help": 1, "info": 1, "contact": 1, "hello": 1,
      "admin": 1, "postmaster": 1, "abuse": 1, "privacy": 1,
      "legal": 1, "security": 1, "notifications": 1,
      "notification": 1, "mailer-daemon": 1
    };
    var BAD_DOMAIN = /(^|\\.)(anthropic\\.com|meta\\.com|facebook\\.com|instagram\\.com|muse\\.ai|example\\.(com|org|net))$/i;
    function cleanEmail(value) {
      if (typeof value !== "string") return null;
      var text = value.trim();
      if (text.length < 5 || text.length > 128) return null;
      if (!EMAIL_FULL.test(text)) return null;
      var at = text.lastIndexOf("@");
      var local = text.substring(0, at);
      var domain = text.substring(at + 1).toLowerCase();
      if (BAD_LOCAL[local.toLowerCase()]) return null;
      if (BAD_DOMAIN.test(domain)) return null;
      if (domain.indexOf("example") !== -1) return null;
      return local + "@" + domain;
    }
    function cleanPhone(value) {
      if (typeof value !== "string") return null;
      var text = value.trim().replace(/[\\s().-]/g, "");
      if (/^(\\+86|86)?1[3-9]\\d{9}$/.test(text)) {
        return text.indexOf("+") === 0 ? text : text.replace(/^86(?=1[3-9])/, "+86");
      }
      if (/^\\+\\d{8,15}$/.test(text)) return text;
      return null;
    }
    function identityFromValue(value) {
      var email = cleanEmail(value);
      if (email) return { identity: email, kind: "email" };
      var phone = cleanPhone(value);
      if (phone) return { identity: phone, kind: "phone" };
      return null;
    }
    var KEY_HINT = /(e-?mail|phone|mobile|telephone|user_?name|login|account|identifier)/i;
    var KEY_SKIP = /(verified|count|token|password|secret|uuid|_id$|^id$)/i;
    function walkJSON(root) {
      var budget = 20000;
      var stack = [{ value: root, depth: 0 }];
      while (stack.length > 0 && budget > 0) {
        var item = stack.pop();
        budget -= 1;
        var value = item.value;
        if (!value || typeof value !== "object" || item.depth > 12) continue;
        if (Array.isArray(value)) {
          for (var i = value.length - 1; i >= 0; i--) {
            stack.push({ value: value[i], depth: item.depth + 1 });
          }
          continue;
        }
        var keys = Object.keys(value);
        for (var k = 0; k < keys.length; k++) {
          var key = keys[k];
          var child = value[key];
          if (typeof child === "string" && !KEY_SKIP.test(key)
              && (KEY_HINT.test(key) || key === "sub")) {
            var found = identityFromValue(child);
            if (found) return found;
          }
          if (child && typeof child === "object") {
            stack.push({ value: child, depth: item.depth + 1 });
          }
        }
      }
      return null;
    }
    var endpoints = [
      "/api/auth/session", "/api/session", "/api/me", "/api/user",
      "/api/account", "/api/profile", "/api/auth/me", "/api/users/me"
    ];
    for (var e = 0; e < endpoints.length; e++) {
      try {
        var controller = new AbortController();
        var timer = setTimeout(function () { controller.abort(); }, 1500);
        var response = await fetch(endpoints[e], {
          method: "GET",
          credentials: "include",
          headers: { "Accept": "application/json" },
          signal: controller.signal
        });
        clearTimeout(timer);
        if (!response.ok) continue;
        var text = await response.text();
        if (!text || text.length > 200000) continue;
        var hit = walkJSON(JSON.parse(text));
        if (hit) {
          return JSON.stringify({
            identity: hit.identity, kind: hit.kind, source: "api"
          });
        }
      } catch (err) {}
    }
    return "{}";
    """

    /// RSC / page-source scan: muse.ai is a Next.js App Router
    /// app, so the signed-in user object often rides in the React
    /// Server Components flight payload (`self.__next_f.push(...)`
    /// script tags) or elsewhere in the HTML source even when it
    /// never reaches storage or visible DOM. Scans script-tag text
    /// (3 MB total budget, per-script cap, `__next_f` scripts first)
    /// then the document HTML (capped), looking for email / phone
    /// patterns — including escaped-JSON forms like
    /// `\"email\":\"a@b.com\"`. A hit is only adopted when the
    /// ±120 characters around it contain an identity key hint
    /// (email/phone/user/account/profile/...), so addresses quoted
    /// inside conversation content embedded in the payload are not
    /// harvested. Same return shape as identityProbeScript.
    static let identityRSCProbeScript = """
    (function () {
      function done(identity, kind) {
        return JSON.stringify({ identity: identity, kind: kind, source: "rsc" });
      }
      try {
        if (!/(^|\\.)muse\\.ai$/i.test(location.hostname)) return "{}";

        var EMAIL_SCAN = /[A-Za-z0-9._%+-]+@[A-Za-z0-9.-]+\\.[A-Za-z]{2,}/g;
        var PHONE_SCAN = /(?:\\+86[\\s-]?|86[\\s-]?)?1[3-9]\\d(?:[\\s-]?\\d){8}|\\+\\d{8,15}/g;
        var BAD_LOCAL = {
          "noreply": 1, "no-reply": 1, "donotreply": 1, "do-not-reply": 1,
          "support": 1, "help": 1, "info": 1, "contact": 1, "hello": 1,
          "admin": 1, "postmaster": 1, "abuse": 1, "privacy": 1,
          "legal": 1, "security": 1, "notifications": 1,
          "notification": 1, "mailer-daemon": 1
        };
        var BAD_DOMAIN = /(^|\\.)(anthropic\\.com|meta\\.com|facebook\\.com|instagram\\.com|muse\\.ai|example\\.(com|org|net))$/i;
        var CONTEXT_HINT = /(e-?mail|phone|mobile|telephone|user|account|profile|viewer|identity|login)/i;
        // Key-like prefix right before the value, plain or escaped
        // JSON: "email":  or \\"email\\":  (and phone/user/...).
        var STRONG_KEY = /\\\\?"(e-?mail(_?address)?|phone(_?number)?|mobile(_?number)?|telephone|user_?name|login|account|identifier)\\\\?"\\s*[:=]\\s*\\\\?"?\\s*$/i;

        function cleanEmail(value) {
          if (typeof value !== "string") return null;
          var text = value.trim();
          if (text.length < 5 || text.length > 128) return null;
          if (!/^[A-Za-z0-9._%+-]+@[A-Za-z0-9.-]+\\.[A-Za-z]{2,}$/.test(text)) return null;
          var at = text.lastIndexOf("@");
          var local = text.substring(0, at);
          var domain = text.substring(at + 1).toLowerCase();
          if (BAD_LOCAL[local.toLowerCase()]) return null;
          if (BAD_DOMAIN.test(domain)) return null;
          if (domain.indexOf("example") !== -1) return null;
          return local + "@" + domain;
        }

        function cleanPhone(value) {
          if (typeof value !== "string") return null;
          var text = value.trim().replace(/[\\s().-]/g, "");
          if (/^(\\+86|86)?1[3-9]\\d{9}$/.test(text)) {
            return text.indexOf("+") === 0 ? text : text.replace(/^86(?=1[3-9])/, "+86");
          }
          if (/^\\+\\d{8,15}$/.test(text)) return text;
          return null;
        }

        var candidates = {};
        var candidateOrder = [];
        function consider(identity, kind, score) {
          var entry = candidates[identity];
          if (!entry) {
            entry = { identity: identity, kind: kind, score: 0, count: 0 };
            candidates[identity] = entry;
            candidateOrder.push(identity);
          }
          entry.count += 1;
          if (score > entry.score) entry.score = score;
        }

        // Score one text blob. baseScore distinguishes script text
        // (2) from raw HTML (1); a context hint is mandatory, a
        // key-like prefix adds the most. Returns nothing; results
        // accumulate in `candidates`.
        function scanText(text, baseScore) {
          if (!text) return;
          var match;
          var guard = 0;
          EMAIL_SCAN.lastIndex = 0;
          while ((match = EMAIL_SCAN.exec(text)) !== null) {
            guard += 1;
            if (guard > 3000) break;
            var email = cleanEmail(match[0]);
            if (!email) continue;
            var from = Math.max(0, match.index - 120);
            var to = Math.min(text.length, match.index + match[0].length + 120);
            if (!CONTEXT_HINT.test(text.substring(from, to))) continue;
            var score = baseScore + 2;
            var prefix = text.substring(Math.max(0, match.index - 64), match.index);
            if (STRONG_KEY.test(prefix)) score += 4;
            consider(email, "email", score);
          }
          guard = 0;
          PHONE_SCAN.lastIndex = 0;
          while ((match = PHONE_SCAN.exec(text)) !== null) {
            guard += 1;
            if (guard > 3000) break;
            var before = match.index > 0 ? text.charAt(match.index - 1) : "";
            var after = text.charAt(match.index + match[0].length) || "";
            if (/\\d/.test(before) || /\\d/.test(after)) continue;
            var phone = cleanPhone(match[0]);
            if (!phone) continue;
            var pFrom = Math.max(0, match.index - 120);
            var pTo = Math.min(text.length, match.index + match[0].length + 120);
            if (!CONTEXT_HINT.test(text.substring(pFrom, pTo))) continue;
            var pScore = baseScore + 2;
            var pPrefix = text.substring(Math.max(0, match.index - 64), match.index);
            if (STRONG_KEY.test(pPrefix)) pScore += 4;
            consider(phone, "phone", pScore);
          }
        }

        // 1) Script tags, __next_f flight chunks first. Budgets keep
        // a huge page from stalling the probe.
        try {
          var scriptNodes = document.querySelectorAll("script");
          var flightTexts = [];
          var otherTexts = [];
          var totalBudget = 3000000;
          var collected = 0;
          for (var s = 0; s < scriptNodes.length && collected < totalBudget; s++) {
            var raw = scriptNodes[s].textContent || "";
            if (!raw) continue;
            var capped = raw.length > 1000000 ? raw.substring(0, 1000000) : raw;
            if (collected + capped.length > totalBudget) {
              capped = capped.substring(0, totalBudget - collected);
            }
            collected += capped.length;
            if (capped.indexOf("__next_f") !== -1) {
              flightTexts.push(capped);
            } else {
              otherTexts.push(capped);
            }
          }
          for (var f = 0; f < flightTexts.length; f++) scanText(flightTexts[f], 2);
          for (var o = 0; o < otherTexts.length; o++) scanText(otherTexts[o], 2);
        } catch (e) {}

        // 2) Whole-document HTML (attributes, meta tags, anything
        // outside script tags), capped.
        try {
          var html = document.documentElement
            ? (document.documentElement.outerHTML || "") : "";
          if (html.length > 4000000) html = html.substring(0, 4000000);
          scanText(html, 1);
        } catch (e) {}

        var best = null;
        var runnerUpScore = -1;
        for (var i = 0; i < candidateOrder.length; i++) {
          var entry = candidates[candidateOrder[i]];
          if (!best || entry.score > best.score
              || (entry.score === best.score && entry.count > best.count)) {
            if (best && best.score > runnerUpScore) runnerUpScore = best.score;
            best = entry;
          } else if (entry.score > runnerUpScore) {
            runnerUpScore = entry.score;
          }
        }
        // Hint-only hits (no key-like prefix, score < 7) are adopted
        // only when unambiguous: two different addresses with the
        // same top score look like conversation content, not the
        // signed-in user object.
        if (best && (best.score >= 7 || runnerUpScore < best.score)) {
          return done(best.identity, best.kind);
        }
      } catch (e) {}
      return "{}";
    })();
    """

    /// Identity diagnostics: structural facts only, for the user to
    /// copy back when detection still fails. Collects page path,
    /// storage key names + value lengths, candidate-endpoint status
    /// codes + top-level JSON field names, script-tag statistics
    /// (count / total size / __next_f presence / identity-pattern
    /// hit counts with nearby key hints), HTML hit counts, and DOM
    /// email candidates with their area tag/class summary. Email /
    /// phone candidates themselves are included (they are the
    /// user's own, and confirming them is the point); cookie
    /// values, tokens, passwords and conversation text never are.
    /// Async body for callAsyncJavaScript; returns a JSON string.
    static let identityDiagnosticScript = """
    var report = {
      host: location.hostname || "",
      path: location.pathname || "",
      storageLocal: [],
      storageSession: [],
      storageIdentity: null,
      storageCandidates: [],
      embeddedIdentity: null,
      endpoints: [],
      scripts: {
        count: 0, total: 0, hasNextF: false,
        emailHits: 0, phoneHits: 0, hints: [], candidates: []
      },
      html: { size: 0, emailHits: 0, phoneHits: 0, candidates: [] },
      dom: { candidates: [] }
    };
    if (!/(^|\\.)muse\\.ai$/i.test(location.hostname)) {
      return JSON.stringify(report);
    }

    var EMAIL_SCAN = /[A-Za-z0-9._%+-]+@[A-Za-z0-9.-]+\\.[A-Za-z]{2,}/g;
    var PHONE_SCAN = /(?:\\+86[\\s-]?|86[\\s-]?)?1[3-9]\\d(?:[\\s-]?\\d){8}|\\+\\d{8,15}/g;
    var BAD_LOCAL = {
      "noreply": 1, "no-reply": 1, "donotreply": 1, "do-not-reply": 1,
      "support": 1, "help": 1, "info": 1, "contact": 1, "hello": 1,
      "admin": 1, "postmaster": 1, "abuse": 1, "privacy": 1,
      "legal": 1, "security": 1, "notifications": 1,
      "notification": 1, "mailer-daemon": 1
    };
    var BAD_DOMAIN = /(^|\\.)(anthropic\\.com|meta\\.com|facebook\\.com|instagram\\.com|muse\\.ai|example\\.(com|org|net))$/i;
    var CONTEXT_HINT = /(e-?mail|phone|mobile|telephone|user|account|profile|viewer|identity|login)/i;
    var STRONG_KEY = /\\\\?"(e-?mail(_?address)?|phone(_?number)?|mobile(_?number)?|telephone|user_?name|login|account|identifier)\\\\?"\\s*[:=]\\s*\\\\?"?\\s*$/i;

    function cleanEmail(value) {
      if (typeof value !== "string") return null;
      var text = value.trim();
      if (text.length < 5 || text.length > 128) return null;
      if (!/^[A-Za-z0-9._%+-]+@[A-Za-z0-9.-]+\\.[A-Za-z]{2,}$/.test(text)) return null;
      var at = text.lastIndexOf("@");
      var local = text.substring(0, at);
      var domain = text.substring(at + 1).toLowerCase();
      if (BAD_LOCAL[local.toLowerCase()]) return null;
      if (BAD_DOMAIN.test(domain)) return null;
      if (domain.indexOf("example") !== -1) return null;
      return local + "@" + domain;
    }
    function cleanPhone(value) {
      if (typeof value !== "string") return null;
      var text = value.trim().replace(/[\\s().-]/g, "");
      if (/^(\\+86|86)?1[3-9]\\d{9}$/.test(text)) {
        return text.indexOf("+") === 0 ? text : text.replace(/^86(?=1[3-9])/, "+86");
      }
      if (/^\\+\\d{8,15}$/.test(text)) return text;
      return null;
    }
    function identityFromValue(value) {
      var email = cleanEmail(value);
      if (email) return { identity: email, kind: "email" };
      var phone = cleanPhone(value);
      if (phone) return { identity: phone, kind: "phone" };
      return null;
    }
    var KEY_HINT = /^(e-?mail(_?address)?|mail|phone(_?number)?|mobile(_?number)?|telephone|tel|account|user_?name|login|identifier)$/i;
    function walkJSON(root) {
      var budget = 20000;
      var stack = [{ value: root, depth: 0 }];
      while (stack.length > 0 && budget > 0) {
        var item = stack.pop();
        budget -= 1;
        var value = item.value;
        if (!value || typeof value !== "object" || item.depth > 12) continue;
        if (Array.isArray(value)) {
          for (var i = value.length - 1; i >= 0; i--) {
            stack.push({ value: value[i], depth: item.depth + 1 });
          }
          continue;
        }
        var keys = Object.keys(value);
        for (var k = 0; k < keys.length; k++) {
          var key = keys[k];
          var child = value[key];
          if (typeof child === "string" && KEY_HINT.test(key)) {
            var found = identityFromValue(child);
            if (found) return found;
          }
          if (child && typeof child === "object") {
            stack.push({ value: child, depth: item.depth + 1 });
          }
        }
      }
      return null;
    }

    // Scan one text blob for identity patterns, recording hit
    // counts, nearby hint words and deduped candidates into `sink`.
    function scanBlob(text, sink) {
      if (!text) return;
      var match;
      var guard = 0;
      EMAIL_SCAN.lastIndex = 0;
      while ((match = EMAIL_SCAN.exec(text)) !== null) {
        guard += 1;
        if (guard > 3000) break;
        var email = cleanEmail(match[0]);
        if (!email) continue;
        sink.emailHits += 1;
        recordCandidate(text, match, email, "email", sink);
      }
      guard = 0;
      PHONE_SCAN.lastIndex = 0;
      while ((match = PHONE_SCAN.exec(text)) !== null) {
        guard += 1;
        if (guard > 3000) break;
        var before = match.index > 0 ? text.charAt(match.index - 1) : "";
        var after = text.charAt(match.index + match[0].length) || "";
        if (/\\d/.test(before) || /\\d/.test(after)) continue;
        var phone = cleanPhone(match[0]);
        if (!phone) continue;
        sink.phoneHits += 1;
        recordCandidate(text, match, phone, "phone", sink);
      }
    }
    function recordCandidate(text, match, identity, kind, sink) {
      var from = Math.max(0, match.index - 120);
      var to = Math.min(text.length, match.index + match[0].length + 120);
      var context = text.substring(from, to);
      var hintMatch = CONTEXT_HINT.exec(context);
      var prefix = text.substring(Math.max(0, match.index - 64), match.index);
      var strong = STRONG_KEY.test(prefix);
      if (hintMatch && sink.hints) {
        var word = hintMatch[1].toLowerCase();
        if (sink.hints.indexOf(word) === -1 && sink.hints.length < 12) {
          sink.hints.push(word);
        }
      }
      for (var i = 0; i < sink.candidates.length; i++) {
        if (sink.candidates[i].v === identity) {
          if (hintMatch) sink.candidates[i].hint = true;
          if (strong) sink.candidates[i].strong = true;
          return;
        }
      }
      if (sink.candidates.length < 12) {
        sink.candidates.push({
          v: identity, kind: kind,
          hint: !!hintMatch, strong: strong
        });
      }
    }

    // Storage: key names + value lengths only, plus identity
    // candidates under the same rules as the probe.
    function describeStorage(storage, out) {
      var BAD_KEY = /(chat|thread|message|draft|compose|conversation|prompt|history|search|cache|analytics|telemetry|transcript)/i;
      var HINT_KEY = /(user|account|profile|auth|session|identity|viewer|current|email|phone|mobile|login)/i;
      try {
        if (!storage) return;
        var count = Math.min(storage.length || 0, 100);
        for (var i = 0; i < count; i++) {
          var key = storage.key(i);
          if (!key) continue;
          var value = "";
          try { value = storage.getItem(key) || ""; } catch (e) {}
          out.push({ k: key.substring(0, 80), len: value.length });
          if (BAD_KEY.test(key) || !value || value.length > 200000) continue;
          if (!report.storageIdentity) {
            var direct = cleanEmail(value);
            if (direct) report.storageIdentity = direct;
            else if (HINT_KEY.test(key)) {
              var directPhone = cleanPhone(value);
              if (directPhone) report.storageIdentity = directPhone;
            }
          }
          if (!report.storageIdentity) {
            try {
              var hit = walkJSON(JSON.parse(value));
              if (hit) report.storageIdentity = hit.identity;
            } catch (e) {}
          }
          var found = value.match(EMAIL_SCAN) || [];
          for (var f = 0; f < found.length; f++) {
            var cleaned = cleanEmail(found[f]);
            if (cleaned
                && report.storageCandidates.indexOf(cleaned) === -1
                && report.storageCandidates.length < 12) {
              report.storageCandidates.push(cleaned);
            }
          }
        }
      } catch (e) {}
    }
    try { describeStorage(window.localStorage, report.storageLocal); } catch (e) {}
    try { describeStorage(window.sessionStorage, report.storageSession); } catch (e) {}

    // Embedded JSON identity (same rule as the probe).
    try {
      var jsonScripts = document.querySelectorAll(
        '#__NEXT_DATA__, script[type="application/json"]'
      );
      for (var s = 0; s < jsonScripts.length && s < 10; s++) {
        var rawJson = jsonScripts[s].textContent || "";
        if (!rawJson || rawJson.length > 2000000) continue;
        try {
          var embeddedHit = walkJSON(JSON.parse(rawJson));
          if (embeddedHit) {
            report.embeddedIdentity = embeddedHit.identity;
            break;
          }
        } catch (e) {}
      }
    } catch (e) {}

    // Script tags + RSC flight payload statistics and candidates.
    try {
      var scriptNodes = document.querySelectorAll("script");
      report.scripts.count = scriptNodes.length;
      var totalBudget = 3000000;
      var collected = 0;
      for (var n = 0; n < scriptNodes.length; n++) {
        var raw = scriptNodes[n].textContent || "";
        report.scripts.total += raw.length;
        if (raw.indexOf("__next_f") !== -1) report.scripts.hasNextF = true;
        if (!raw || collected >= totalBudget) continue;
        var capped = raw.length > 1000000 ? raw.substring(0, 1000000) : raw;
        if (collected + capped.length > totalBudget) {
          capped = capped.substring(0, totalBudget - collected);
        }
        collected += capped.length;
        scanBlob(capped, report.scripts);
      }
    } catch (e) {}

    // Whole-document HTML statistics and candidates.
    try {
      var html = document.documentElement
        ? (document.documentElement.outerHTML || "") : "";
      report.html.size = html.length;
      if (html.length > 4000000) html = html.substring(0, 4000000);
      scanBlob(html, report.html);
    } catch (e) {}

    // DOM account-area candidates with area tag/class summary.
    try {
      var nodes = document.querySelectorAll(
        'header, nav, aside, [role="navigation"], [role="menu"], ' +
        '[role="dialog"], [role="banner"], ' +
        '[data-testid*="account" i], [data-testid*="profile" i], ' +
        '[data-testid*="user" i], [data-testid*="settings" i], ' +
        '[class*="account" i], [class*="profile" i], ' +
        '[class*="user-menu" i], [class*="usermenu" i], ' +
        '[class*="sidebar" i], [class*="drawer" i]'
      );
      var seenDom = {};
      for (var a = 0; a < nodes.length && a < 60; a++) {
        var node = nodes[a];
        if (node.closest('[data-message-item], [data-testid*="message" i]')) continue;
        var text = (node.innerText || "").substring(0, 8000);
        var emails = text.match(EMAIL_SCAN) || [];
        for (var m = 0; m < emails.length; m++) {
          var cleanedDom = cleanEmail(emails[m]);
          if (!cleanedDom || seenDom[cleanedDom]) continue;
          seenDom[cleanedDom] = 1;
          var cls = "";
          try {
            cls = String(node.className || "").split(/\\s+/).slice(0, 2).join(".");
          } catch (e) {}
          var area = (node.tagName || "?").toLowerCase()
            + (cls ? "." + cls.substring(0, 60) : "");
          if (report.dom.candidates.length < 12) {
            report.dom.candidates.push({ v: cleanedDom, area: area });
          }
        }
      }
    } catch (e) {}

    // Candidate endpoints: status + top-level field names only.
    var endpoints = [
      "/api/auth/session", "/api/session", "/api/me", "/api/user",
      "/api/account", "/api/profile", "/api/auth/me", "/api/users/me"
    ];
    for (var e = 0; e < endpoints.length; e++) {
      var entry = { path: endpoints[e], status: 0, keys: [], identity: null };
      try {
        var controller = new AbortController();
        var timer = setTimeout(function () { controller.abort(); }, 1500);
        var response = await fetch(endpoints[e], {
          method: "GET",
          credentials: "include",
          headers: { "Accept": "application/json" },
          signal: controller.signal
        });
        clearTimeout(timer);
        entry.status = response.status;
        if (response.ok) {
          var body = await response.text();
          if (body && body.length <= 200000) {
            try {
              var parsed = JSON.parse(body);
              if (parsed && typeof parsed === "object"
                  && !Array.isArray(parsed)) {
                entry.keys = Object.keys(parsed).slice(0, 40);
              }
              var apiHit = walkJSON(parsed);
              if (apiHit) entry.identity = apiHit.identity;
            } catch (err) {}
          }
        }
      } catch (err) {
        entry.status = 0;
      }
      report.endpoints.push(entry);
    }

    return JSON.stringify(report);
    """


    static let currentPageInfoScript = """
    (function () {
      var selected = "";
      try { selected = String(window.getSelection ? window.getSelection().toString() : ""); } catch (e) {}
      return JSON.stringify({
        title: document.title || "",
        url: location.href,
        selectedText: selected.substring(0, 8000)
      });
    })();
    """

    /// Fills the composer with text without sending. Appends to any
    /// existing draft instead of destroying it. Returns "filled" or
    /// "notfound".
    static func fillComposerScript(text: String) -> String {
        let literal = jsStringLiteral(text)
        return """
        (function () {
          var text = \(literal);
          try {
            var candidates = document.querySelectorAll(
              'textarea, [contenteditable="true"], [role="textbox"]'
            );
            var target = null;
            for (var i = candidates.length - 1; i >= 0; i--) {
              var el = candidates[i];
              var rects = el.getClientRects();
              if (!rects || rects.length === 0) continue;
              if (el.disabled || el.readOnly) continue;
              var style = window.getComputedStyle(el);
              if (style.display === "none" || style.visibility === "hidden") continue;
              target = el;
              break;
            }
            if (!target) return "notfound";
            target.focus();
            if (target.tagName === "TEXTAREA" || target.tagName === "INPUT") {
              var existing = target.value || "";
              var next = existing ? existing + "\\n\\n" + text : text;
              var prototype = target.tagName === "TEXTAREA"
                ? window.HTMLTextAreaElement.prototype
                : window.HTMLInputElement.prototype;
              var descriptor = Object.getOwnPropertyDescriptor(prototype, "value");
              if (descriptor && descriptor.set) {
                descriptor.set.call(target, next);
              } else {
                target.value = next;
              }
              target.dispatchEvent(new Event("input", { bubbles: true }));
              target.dispatchEvent(new Event("change", { bubbles: true }));
              try { target.setSelectionRange(next.length, next.length); } catch (e) {}
              return "filled";
            }
            var selection = window.getSelection();
            if (selection) {
              var range = document.createRange();
              range.selectNodeContents(target);
              range.collapse(false);
              selection.removeAllRanges();
              selection.addRange(range);
            }
            var existingText = (target.innerText || "").trim();
            var insert = existingText ? "\\n\\n" + text : text;
            if (!document.execCommand("insertText", false, insert)) {
              target.textContent = existingText ? existingText + "\\n\\n" + text : text;
            }
            target.dispatchEvent(new InputEvent("input", { bubbles: true }));
            return "filled";
          } catch (e) {
            return "notfound";
          }
        })();
        """
    }

    // MARK: - Shared-space file feeding

    /// Starts a chunked file transfer into the page. The native side
    /// then appends base64 chunks (each raw chunk a multiple of 3
    /// bytes, so the base64 strings concatenate cleanly) and finally
    /// calls feedAssembleScript. Chunking keeps every single
    /// evaluateJavaScript payload modest for multi-MB files.
    static let feedBeginScript = """
    (function () {
      window.__museFeedChunks = [];
      return "ready";
    })();
    """

    static func feedAppendScript(base64Chunk: String) -> String {
        // Base64 alphabet needs no escaping inside a JS string.
        return """
        (function () {
          if (!window.__museFeedChunks) return "lost";
          window.__museFeedChunks.push("\(base64Chunk)");
          return "ok";
        })();
        """
    }

    /// Rebuilds the File from the transferred chunks and tries, in
    /// order: (1) assigning it to a page file input via DataTransfer
    /// plus input/change events, (2) a synthetic drop on the composer
    /// area, (3) a synthetic paste on the composer. Returns "input",
    /// "drop", "paste" or "notfound". Attachment only — nothing here
    /// ever presses send.
    static func feedAssembleScript(fileName: String, mimeType: String) -> String {
        let nameLiteral = jsStringLiteral(fileName)
        let mimeLiteral = jsStringLiteral(mimeType)
        return """
        (function () {
          var fileName = \(nameLiteral);
          var mimeType = \(mimeLiteral);
          try {
            var chunks = window.__museFeedChunks;
            if (!chunks || chunks.length === 0) return "notfound";
            var binary = atob(chunks.join(""));
            var bytes = new Uint8Array(binary.length);
            for (var i = 0; i < binary.length; i++) {
              bytes[i] = binary.charCodeAt(i);
            }
            var file = new File([bytes], fileName, {
              type: mimeType || "application/octet-stream",
              lastModified: Date.now()
            });
            function makeTransfer() {
              var transfer = new DataTransfer();
              transfer.items.add(file);
              return transfer;
            }
            function visible(el) {
              if (!el || el.disabled) return false;
              var style = window.getComputedStyle(el);
              return style.display !== "none" && style.visibility !== "hidden";
            }
            // 1) File input assignment (the reliable path when the
            //    upload control exists in the DOM, even if hidden).
            var inputs = document.querySelectorAll('input[type="file"]');
            var ordered = [];
            for (var a = 0; a < inputs.length; a++) {
              if (visible(inputs[a])) ordered.push(inputs[a]);
            }
            for (var b = 0; b < inputs.length; b++) {
              if (!visible(inputs[b])) ordered.push(inputs[b]);
            }
            for (var c = 0; c < ordered.length; c++) {
              var input = ordered[c];
              try {
                input.files = makeTransfer().files;
                if (input.files && input.files.length > 0) {
                  input.dispatchEvent(new Event("input", { bubbles: true }));
                  input.dispatchEvent(new Event("change", { bubbles: true }));
                  window.__museFeedChunks = null;
                  return "input";
                }
              } catch (e) {}
            }
            // Locate the composer for drop/paste attempts.
            var candidates = document.querySelectorAll(
              'textarea, [contenteditable="true"], [role="textbox"]'
            );
            var composer = null;
            for (var d = candidates.length - 1; d >= 0; d--) {
              var el = candidates[d];
              var rects = el.getClientRects();
              if (rects && rects.length > 0 && visible(el) && !el.readOnly) {
                composer = el;
                break;
              }
            }
            var dropTarget = composer || document.body;
            // 2) Synthetic drag & drop.
            try {
              var transfer = makeTransfer();
              var rect = dropTarget.getBoundingClientRect
                ? dropTarget.getBoundingClientRect()
                : { left: 0, top: 0, width: 0, height: 0 };
              var init = {
                bubbles: true,
                cancelable: true,
                clientX: rect.left + rect.width / 2,
                clientY: rect.top + rect.height / 2,
                dataTransfer: transfer
              };
              dropTarget.dispatchEvent(new DragEvent("dragenter", init));
              dropTarget.dispatchEvent(new DragEvent("dragover", init));
              var dropped = dropTarget.dispatchEvent(new DragEvent("drop", init));
              if (!dropped) {
                // A handler called preventDefault: it took the drop.
                window.__museFeedChunks = null;
                return "drop";
              }
            } catch (e) {}
            // 3) Synthetic paste into the composer.
            if (composer) {
              try {
                composer.focus();
                var pasteTransfer = makeTransfer();
                var pasteEvent = new ClipboardEvent("paste", {
                  bubbles: true,
                  cancelable: true,
                  clipboardData: pasteTransfer
                });
                var pasted = composer.dispatchEvent(pasteEvent);
                if (!pasted) {
                  window.__museFeedChunks = null;
                  return "paste";
                }
              } catch (e) {}
            }
            return "notfound";
          } catch (e) {
            return "notfound";
          }
        })();
        """
    }

    static let feedCleanupScript = """
    (function () {
      window.__museFeedChunks = null;
      return "cleaned";
    })();
    """

    // MARK: - Workflow dispatch (clean-room)

    /// Fills the composer with exactly `text`, replacing only an empty
    /// composer or our own previous workflow draft (recognised by the
    /// marker line). An unrelated user draft is never destroyed:
    /// returns "draft" so the engine can stop and ask. Other returns:
    /// "filled" / "notfound".
    static func workflowFillScript(text: String) -> String {
        let literal = jsStringLiteral(text)
        let marker = jsStringLiteral(WorkflowPrompts.marker)
        return """
        (function () {
          var text = \(literal);
          var marker = \(marker);
          try {
            var candidates = document.querySelectorAll(
              'textarea, [contenteditable="true"], [role="textbox"]'
            );
            var target = null;
            for (var i = candidates.length - 1; i >= 0; i--) {
              var el = candidates[i];
              var rects = el.getClientRects();
              if (!rects || rects.length === 0) continue;
              if (el.disabled || el.readOnly) continue;
              var style = window.getComputedStyle(el);
              if (style.display === "none" || style.visibility === "hidden") continue;
              target = el;
              break;
            }
            if (!target) return "notfound";
            var existing = target.tagName === "TEXTAREA" || target.tagName === "INPUT"
              ? (target.value || "")
              : (target.innerText || "");
            var existingTrimmed = existing.trim();
            if (existingTrimmed && existingTrimmed.indexOf(marker) !== 0) {
              return "draft";
            }
            target.focus();
            if (target.tagName === "TEXTAREA" || target.tagName === "INPUT") {
              var prototype = target.tagName === "TEXTAREA"
                ? window.HTMLTextAreaElement.prototype
                : window.HTMLInputElement.prototype;
              var descriptor = Object.getOwnPropertyDescriptor(prototype, "value");
              if (descriptor && descriptor.set) {
                descriptor.set.call(target, text);
              } else {
                target.value = text;
              }
              target.dispatchEvent(new Event("input", { bubbles: true }));
              target.dispatchEvent(new Event("change", { bubbles: true }));
              try { target.setSelectionRange(text.length, text.length); } catch (e) {}
              return "filled";
            }
            var selection = window.getSelection();
            if (selection) {
              var range = document.createRange();
              range.selectNodeContents(target);
              selection.removeAllRanges();
              selection.addRange(range);
            }
            if (!document.execCommand("insertText", false, text)) {
              target.textContent = text;
            }
            target.dispatchEvent(new InputEvent("input", { bubbles: true }));
            return "filled";
          } catch (e) {
            return "notfound";
          }
        })();
        """
    }

    /// Clicks the composer's send button. Only a visible, enabled
    /// button whose label is a send label qualifies; stop/approve
    /// buttons never match. Returns "clicked" / "disabled" /
    /// "notfound".
    static let workflowSendScript = """
    (function () {
      try {
        function labelOf(el) {
          var text = (el.innerText || el.textContent || "").trim();
          if (!text) text = (el.getAttribute && el.getAttribute("aria-label") || "").trim();
          if (!text) text = (el.getAttribute && el.getAttribute("title") || "").trim();
          return text.replace(/\\s+/g, " ");
        }
        function isVisible(el) {
          if (!el || !el.isConnected) return false;
          var rects = el.getClientRects();
          if (!rects || rects.length === 0) return false;
          var style = window.getComputedStyle(el);
          return style.display !== "none" && style.visibility !== "hidden" && style.opacity !== "0";
        }
        var buttons = document.querySelectorAll('button, [role="button"]');
        var disabledMatch = false;
        // Last matching button wins: the composer send control sits
        // after message-level action buttons in DOM order.
        for (var i = buttons.length - 1; i >= 0; i--) {
          var button = buttons[i];
          if (!isVisible(button)) continue;
          var label = labelOf(button);
          if (!/^(send|send message|submit|发送|发送消息)$/i.test(label)) continue;
          if (button.disabled || button.getAttribute("aria-disabled") === "true") {
            disabledMatch = true;
            continue;
          }
          button.click();
          return "clicked";
        }
        return disabledMatch ? "disabled" : "notfound";
      } catch (e) {
        return "notfound";
      }
    })();
    """

    /// Snapshot for workflow step tracking: task-probe status plus the
    /// latest assistant message text. Assistant candidates come from
    /// role/testid-marked nodes first; the fallback is the last
    /// substantial block inside the conversation log region. Sidebar,
    /// header, nav and composer content are excluded. Bounded and
    /// fail-open; returns a JSON string.
    static let workflowSnapshotScript = """
    (function () {
      var result = {
        status: "unknown", assistantText: "", assistantCount: 0,
        lastCodeText: "", composerLength: 0,
        title: document.title || "", url: location.href
      };
      try {
        try {
          if (typeof window.__mlTaskProbeSnapshot === "function") {
            var probe = JSON.parse(window.__mlTaskProbeSnapshot());
            if (probe && probe.status) result.status = probe.status;
          }
        } catch (e) {}
        function clean(text, cap) {
          return (text || "").replace(/\\u00a0/g, " ").trim().substring(0, cap);
        }
        function inExcludedArea(el) {
          var node = el;
          while (node && node !== document.body) {
            var tag = (node.tagName || "").toLowerCase();
            if (tag === "header" || tag === "nav" || tag === "aside" || tag === "footer") return true;
            var hint = ((node.className && node.className.baseVal !== undefined
              ? node.className.baseVal : node.className) || "") + " " +
              (node.getAttribute && (node.getAttribute("data-testid") || "") || "");
            if (/(sidebar|drawer|composer|input-area|toolbar)/i.test(hint)) return true;
            node = node.parentElement;
          }
          return false;
        }
        function collect(selector) {
          var out = [];
          var nodes = document.querySelectorAll(selector);
          for (var i = 0; i < nodes.length; i++) {
            var el = nodes[i];
            if (inExcludedArea(el)) continue;
            var text = clean(el.innerText || el.textContent || "", 80000);
            if (text.length < 2) continue;
            // Skip containers that merely wrap another candidate.
            var wraps = false;
            for (var j = 0; j < nodes.length; j++) {
              if (j !== i && el.contains(nodes[j])) { wraps = true; break; }
            }
            if (wraps) continue;
            out.push(text);
          }
          return out;
        }
        var texts = collect(
          '[data-role="assistant"], [data-author="assistant"], ' +
          '[data-testid*="assistant" i], [class*="assistant-message" i]'
        );
        if (texts.length === 0) {
          texts = collect('[data-message-item="true"], [data-testid*="message" i]');
          // Message items include the user's own turns; when the
          // workflow prompt marker is visible, everything up to and
          // including it is history, the reply is after it.
          var markerIndex = -1;
          for (var m = texts.length - 1; m >= 0; m--) {
            if (texts[m].indexOf("[ML-WORKFLOW]") === 0 ||
                texts[m].indexOf("[ML-WORKFLOW]") > -1) { markerIndex = m; break; }
          }
          if (markerIndex >= 0) {
            texts = texts.slice(markerIndex + 1);
          }
        }
        if (texts.length === 0) {
          var log = document.querySelector('[role="log"], main');
          if (log) {
            var blocks = log.querySelectorAll('article, [class*="message" i]');
            var fallback = [];
            for (var b = 0; b < blocks.length; b++) {
              if (inExcludedArea(blocks[b])) continue;
              var blockText = clean(blocks[b].innerText || "", 80000);
              if (blockText.length >= 2) fallback.push(blockText);
            }
            var lastMarker = -1;
            for (var f = fallback.length - 1; f >= 0; f--) {
              if (fallback[f].indexOf("[ML-WORKFLOW]") > -1) { lastMarker = f; break; }
            }
            texts = lastMarker >= 0 ? fallback.slice(lastMarker + 1) : fallback;
          }
        }
        result.assistantCount = texts.length;
        if (texts.length > 0) {
          result.assistantText = texts[texts.length - 1];
        }
        var codes = document.querySelectorAll('pre code, pre');
        for (var c = codes.length - 1; c >= 0; c--) {
          if (inExcludedArea(codes[c])) continue;
          var codeText = clean(codes[c].innerText || codes[c].textContent || "", 80000);
          if (codeText.indexOf("{") > -1 || codeText.indexOf("[") > -1) {
            result.lastCodeText = codeText;
            break;
          }
        }
        var composer = document.querySelector(
          'textarea, [contenteditable="true"], [role="textbox"]'
        );
        if (composer) {
          var value = composer.tagName === "TEXTAREA" || composer.tagName === "INPUT"
            ? (composer.value || "")
            : (composer.innerText || "");
          result.composerLength = value.trim().length;
        }
      } catch (e) {}
      return JSON.stringify(result);
    })();
    """

    private static func jsStringLiteral(_ value: String) -> String {
        guard let data = try? JSONSerialization.data(withJSONObject: [value]),
              let encoded = String(data: data, encoding: .utf8),
              encoded.count >= 2 else {
            return "\"\""
        }
        return String(encoded.dropFirst().dropLast())
    }

}
