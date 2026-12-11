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

    private static func jsStringLiteral(_ value: String) -> String {
        guard let data = try? JSONSerialization.data(withJSONObject: [value]),
              let encoded = String(data: data, encoding: .utf8),
              encoded.count >= 2 else {
            return "\"\""
        }
        return String(encoded.dropFirst().dropLast())
    }

}
