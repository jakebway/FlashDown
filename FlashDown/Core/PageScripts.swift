import Foundation

/// JavaScript that runs inside every page the browser opens.
enum PageScripts {
    static let guardScript = """
    (function(){
      function foreign(a) {
        try { return new URL(a.href, location.href).origin !== location.origin; } catch (e) { return false; }
      }
      var ac = HTMLAnchorElement.prototype.click;
      HTMLAnchorElement.prototype.click = function() {
        if (this.target === '_blank' && !this.hasAttribute('download') && foreign(this)) { return; }
        return ac.apply(this, arguments);
      };
      document.addEventListener('click', function(e) {
        if (e.isTrusted) return;
        var a = e.target && e.target.closest && e.target.closest('a');
        if (a && a.target === '_blank' && !a.hasAttribute('download') && foreign(a)) { e.preventDefault(); e.stopImmediatePropagation(); }
      }, true);
      var open = window.open;
      window.open = function(){
        if (navigator.userActivation && !navigator.userActivation.isActive) { return null; }
        return open.apply(window, arguments);
      };
    })();
    """

    /// Runs in every frame before the page does. It watches fetch(), XMLHttpRequest and <video>/<audio> elements and
    /// reports any video or audio address it sees (streaming pieces like .ts and .m4s are skipped).
    static let sniffScript = #"""
    (function(){
      if (window.__fdHook) return; window.__fdHook = true;
      var seen = {};
      var seg = /\.(ts|m4s|cmfv|cmfa|vtt|srt)(\?|#|$)/i;
      var media = /\.(mp4|m4v|webm|mov|mkv|m3u8|mp3|m4a|aac|ogg|oga|flac|wav)(\?|#|$)/i;
      function post(u, ct) {
        try { u = new URL(u, location.href).href; } catch (e) { return; }
        if (!/^https?:/i.test(u) || seen[u]) return;
        ct = ct || '';
        if (seg.test(u) || /mp2t|iso\.segment/i.test(ct)) return;
        if (!(media.test(u) || /^(video|audio)\//i.test(ct) || /mpegurl/i.test(ct))) return;
        seen[u] = 1;
        try { window.webkit.messageHandlers.fdMedia.postMessage({url: u, ct: ct}); } catch (e) {}
      }
      var f = window.fetch;
      if (f) window.fetch = function() {
        var a = arguments[0], u = (a && a.url) ? a.url : String(a);
        post(u, '');
        var p = f.apply(this, arguments);
        try { p.then(function(r) { try { post(r.url || u, r.headers.get('content-type')); } catch (e) {} }).catch(function() {}); } catch (e) {}
        return p;
      };
      var o = XMLHttpRequest.prototype.open;
      XMLHttpRequest.prototype.open = function(m, u) {
        var x = this; x.__fdu = u;
        try { post(u, ''); } catch (e) {}
        x.addEventListener('readystatechange', function() {
          if (x.readyState === 2) { try { post(x.responseURL || x.__fdu, x.getResponseHeader('content-type')); } catch (e) {} }
        });
        return o.apply(this, arguments);
      };
      function el(e) {
        if (!e || !e.currentSrc || /^blob:/.test(e.currentSrc)) return;
        post(e.currentSrc, 'video/*');
      }
      function qnum(t) { var m = String(t || '').match(/(2160|1440|1080|720|576|540|480|360|240)/); return m ? parseInt(m[1], 10) : 0; }
      function sourcesOf(v) {
        var out = [];
        try {
          var list = v.querySelectorAll('source');
          for (var i = 0; i < list.length; i++) {
            var s = list[i], u = s.src || s.getAttribute('src');
            if (!u) continue;
            var q = qnum(s.getAttribute('size')) || qnum(s.getAttribute('res')) || qnum(s.getAttribute('data-res')) ||
                    qnum(s.getAttribute('label')) || qnum(s.getAttribute('title')) || qnum(u);
            out.push({url: u, q: q});
          }
        } catch (e) {}
        return out;
      }
      // Invisible ad layers: a see-through box laid over the page that swallows taps and opens an ad. When a tap lands on
      // one, remove it and pass the tap to whatever is really underneath.
      function isGhost(e) {
        try {
          if (!e || e === document.body || e === document.documentElement || e.tagName === 'VIDEO') return false;
          // The player's own click layer (play/pause catcher) is not an ad.
          if (e.closest && e.closest('[class*=player i],[class*=plyr],[class*=jw-],[class*=vjs-]')) return false;
          var cs = getComputedStyle(e), r = e.getBoundingClientRect();
          var area = r.width * r.height, vp = window.innerWidth * window.innerHeight;
          if (area < 1500 || cs.visibility === 'hidden') return false;
          if (e.querySelector && e.querySelector('video')) return false;
          var pos = cs.position === 'fixed' || cs.position === 'absolute';
          var seeThrough = parseFloat(cs.opacity) <= 0.03 ||
            ((cs.backgroundColor === 'rgba(0, 0, 0, 0)' || cs.backgroundColor === 'transparent') && cs.backgroundImage === 'none' &&
             !(e.innerText || '').trim() && !(e.querySelector && e.querySelector('img,svg,canvas,picture,video,input,button')) && e.tagName !== 'IFRAME');
          if (e.tagName === 'IFRAME' && parseFloat(cs.opacity) > 0.03) return false;
          var z = parseInt(cs.zIndex, 10) || 0;
          var overlay = pos && (area > vp * 0.2 || z >= 1000);
          var adLink = e.tagName === 'A' && (e.target === '_blank' || /^https?:/.test(e.href || ''));
          return seeThrough && (overlay || (adLink && pos));
        } catch (x) { return false; }
      }
      function clearGhosts(ev) {
        try {
          if (window !== window.top) return;
          var guard = 0, e = document.elementFromPoint(ev.clientX, ev.clientY);
          while (e && guard++ < 4) {
            var g = e; while (g && g !== document.body && !isGhost(g)) g = g.parentElement;
            if (!g || g === document.body) return;
            g.style.setProperty('display', 'none', 'important');
            ev.preventDefault(); ev.stopPropagation(); if (ev.stopImmediatePropagation) ev.stopImmediatePropagation();
            e = document.elementFromPoint(ev.clientX, ev.clientY);
          }
        } catch (x) {}
      }
      ['pointerdown', 'touchstart', 'click'].forEach(function(t) { document.addEventListener(t, clearGhosts, {capture: true, passive: false}); });
      // Pages that load their video natively (no fetch or XHR) still show up in the resource timeline.
      var seenResources = 0;
      setInterval(function() {
        try {
          var entries = performance.getEntriesByType('resource');
          for (; seenResources < entries.length; seenResources++) {
            if (/\.(m3u8|mp4|webm|mov|m4v)(\?|$)/i.test(entries[seenResources].name)) post(entries[seenResources].name, '');
          }
        } catch (e) {}
      }, 1000);
      // Tell the app when a video goes full screen (native player or the page's own), so it can add its Download button.
      function inFullscreen(ev) {
        var v = ev.target, mode = v && v.webkitPresentationMode;
        return ev.type === 'webkitbeginfullscreen' || mode === 'fullscreen' || !!(document.fullscreenElement || document.webkitFullscreenElement);
      }
      ['webkitbeginfullscreen', 'webkitendfullscreen', 'webkitpresentationmodechanged', 'fullscreenchange', 'webkitfullscreenchange'].forEach(function(type) {
        document.addEventListener(type, function(ev) {
          var v = ev.target && ev.target.tagName === 'VIDEO' ? ev.target : document.querySelector('video');
          try { window.webkit.messageHandlers.fdMedia.postMessage({fs: inFullscreen(ev), t: v ? (v.currentTime || 0) : 0}); } catch (e) {}
        }, true);
      });
      // Our player was closed: carry on in the page's own video from where it got to.
      window.addEventListener('message', function(ev) {
        var d = ev.data;
        if (typeof d !== 'string' || d.indexOf('__fdResume:') !== 0) return;
        var p = d.split(':'), t = parseFloat(p[1]), playIt = p[2] === '1';
        document.querySelectorAll('video').forEach(function(v) {
          var r = v.getBoundingClientRect();
          if (((r.width < 120 || r.height < 68) && !(r.width === 0 && v.duration >= 30)) || (v.muted && v.loop)) return;
          try { if (isFinite(t) && t > 0 && v.duration > 0) v.currentTime = t; if (playIt) v.play(); } catch (e) {}
        });
        for (var i = 0; i < window.frames.length; i++) { try { window.frames[i].postMessage(d, '*'); } catch (e) {} }
      });
      var pressTimer = null, px = 0, py = 0;
      function videoAt(x, y) {
        try {
          var els = document.elementsFromPoint(x, y);
          for (var i = 0; i < els.length; i++) { if (els[i].tagName === 'VIDEO') return els[i]; }
        } catch (e) {}
        return null;
      }
      document.addEventListener('touchstart', function(ev) {
        clearTimeout(pressTimer);
        if (ev.touches.length !== 1) return;
        px = ev.touches[0].clientX; py = ev.touches[0].clientY;
        if (videoAt(px, py)) { try { window.webkit.messageHandlers.fdMedia.postMessage({tap: true}); } catch (e) {} }
        pressTimer = setTimeout(function() {
          var v = videoAt(px, py);
          if (!v) return;
          var u = v.currentSrc || v.src || '';
          try { window.webkit.messageHandlers.fdMedia.postMessage({url: /^https?:/i.test(u) ? u : '', ct: 'video/*', press: true, sources: sourcesOf(v), h: v.videoHeight || 0}); } catch (e) {}
        }, 550);
      }, {capture: true, passive: true});
      document.addEventListener('touchmove', function(ev) {
        var t = ev.touches[0];
        if (t && Math.abs(t.clientX - px) < 12 && Math.abs(t.clientY - py) < 12) return;
        clearTimeout(pressTimer);
      }, {capture: true, passive: true});
      ['touchend', 'touchcancel'].forEach(function(n) {
        document.addEventListener(n, function() { clearTimeout(pressTimer); }, {capture: true, passive: true});
      });
      ['loadstart', 'loadedmetadata', 'play'].forEach(function(t) {
        document.addEventListener(t, function(ev) { el(ev.target); }, true);
      });
    })();
    """#
}
