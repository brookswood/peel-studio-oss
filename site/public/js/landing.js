/* ==========================================================================
   Peel Studio — Landing Page Interactions & Google Sign-In Dialog
   Zero external dependencies on initial load.
   Lazy-loads https://accounts.google.com/gsi/client ONLY when Sign In opens.
   ========================================================================== */

(function () {
  'use strict';

  var GSI_SCRIPT_URL = 'https://accounts.google.com/gsi/client';
  var AUTH_CONFIG_URL = '/web/auth/config';
  var AUTH_GOOGLE_URL = '/web/auth/google';

  /* ------------------------------------------------------------------------
     1. Mobile Navigation Drawer
     ------------------------------------------------------------------------ */
  function initMobileNav() {
    var toggleBtn = document.getElementById('nav-toggle');
    var drawer = document.getElementById('mobile-drawer');
    if (!toggleBtn || !drawer) return;

    function setOpen(open) {
      drawer.classList.toggle('is-open', open);
      toggleBtn.setAttribute('aria-expanded', open ? 'true' : 'false');
      toggleBtn.setAttribute('aria-label', open ? 'Close menu' : 'Open menu');
    }

    toggleBtn.addEventListener('click', function () {
      var isOpen = drawer.classList.contains('is-open');
      setOpen(!isOpen);
    });

    drawer.querySelectorAll('[data-close-drawer]').forEach(function (el) {
      el.addEventListener('click', function () {
        setOpen(false);
      });
    });

    document.addEventListener('keydown', function (event) {
      if (event.key === 'Escape' && drawer.classList.contains('is-open')) {
        setOpen(false);
        toggleBtn.focus();
      }
    });
  }

  /* ------------------------------------------------------------------------
     2. Interactive ZEST Layered Poster Studio Demo
     ------------------------------------------------------------------------ */
  function initPosterDemo() {
    var svg = document.getElementById('zest-poster-svg');
    var layersRoot = document.getElementById('poster-layers');
    var listEl = document.getElementById('layer-list');
    var countEl = document.getElementById('layer-visible-count');
    var summaryEl = document.getElementById('selected-layer-summary');
    var coordX = document.getElementById('coord-x');
    var coordY = document.getElementById('coord-y');
    var coordW = document.getElementById('coord-w');
    var coordH = document.getElementById('coord-h');
    var peelBtn = document.getElementById('toggle-peel-btn');
    var heroPeelBtn = document.getElementById('hero-peel-trigger');
    var resetBtn = document.getElementById('reset-poster-btn');
    var selOverlay = document.getElementById('selection-overlay');

    if (!svg || !layersRoot || !listEl) return;

    var initialOrder = [];
    var layerMap = {};

    Array.prototype.slice.call(layersRoot.querySelectorAll('.poster-layer')).forEach(function (node) {
      var id = node.getAttribute('data-layer-id');
      var boxParts = (node.getAttribute('data-box') || '0,0,100,100').split(',').map(Number);
      initialOrder.push(id);
      layerMap[id] = {
        id: id,
        node: node,
        name: node.getAttribute('data-name') || id,
        kind: node.getAttribute('data-kind') || 'Layer',
        swatch: node.getAttribute('data-swatch') || '#F5B800',
        box: { x: boxParts[0], y: boxParts[1], w: boxParts[2], h: boxParts[3] },
        visible: true
      };
    });

    // State: order is bottom-to-top (SVG paint order)
    var state = {
      order: initialOrder.slice(),
      selectedId: 'citrus',
      peeled: false
    };

    function setElAttrs(id, attrs) {
      var el = document.getElementById(id);
      if (!el) return;
      Object.keys(attrs).forEach(function (k) {
        el.setAttribute(k, String(attrs[k]));
      });
    }

    function updateSelectionOverlay() {
      if (!selOverlay) return;
      var layer = layerMap[state.selectedId];
      if (!layer || !layer.visible) {
        selOverlay.setAttribute('opacity', '0');
        if (summaryEl) {
          summaryEl.textContent = layer
            ? 'Hidden: ' + layer.name + ' (' + layer.kind + ')'
            : 'No layer selected';
        }
        return;
      }

      selOverlay.setAttribute('opacity', '1');
      var b = layer.box;
      var cx = b.x + b.w / 2;
      var cy = b.y + b.h / 2;

      setElAttrs('sel-box', { x: b.x, y: b.y, width: b.w, height: b.h });
      setElAttrs('sel-rot-stem', { x1: cx, y1: b.y, x2: cx, y2: Math.max(8, b.y - 18) });
      setElAttrs('sel-rot-knob', { cx: cx, cy: Math.max(6, b.y - 21) });

      setElAttrs('sel-h-tl', { x: b.x - 4, y: b.y - 4 });
      setElAttrs('sel-h-tc', { x: cx - 4, y: b.y - 4 });
      setElAttrs('sel-h-tr', { x: b.x + b.w - 4, y: b.y - 4 });
      setElAttrs('sel-h-ml', { x: b.x - 4, y: cy - 4 });
      setElAttrs('sel-h-mr', { x: b.x + b.w - 4, y: cy - 4 });
      setElAttrs('sel-h-bl', { x: b.x - 4, y: b.y + b.h - 4 });
      setElAttrs('sel-h-bc', { x: cx - 4, y: b.y + b.h - 4 });
      setElAttrs('sel-h-br', { x: b.x + b.w - 4, y: b.y + b.h - 4 });

      var tagText = layer.name + ' · ' + b.w + '×' + b.h;
      var tagWidth = Math.max(112, tagText.length * 6.5 + 16);
      var tagX = Math.min(Math.max(8, b.x), 392 - tagWidth);
      var tagY = b.y + b.h + 10 > 474 ? Math.max(10, b.y - 28) : b.y + b.h + 10;

      setElAttrs('sel-tag-group', { transform: 'translate(' + tagX + ', ' + tagY + ')' });
      setElAttrs('sel-tag-bg', { width: tagWidth });
      var tagTextEl = document.getElementById('sel-tag-text');
      if (tagTextEl) tagTextEl.textContent = tagText;

      if (summaryEl) summaryEl.textContent = 'Selected: ' + layer.name + ' (' + layer.kind + ')';
      if (coordX) coordX.textContent = String(b.x);
      if (coordY) coordY.textContent = String(b.y);
      if (coordW) coordW.textContent = String(b.w);
      if (coordH) coordH.textContent = String(b.h);
    }

    function syncSvgDom() {
      state.order.forEach(function (id, index) {
        var layer = layerMap[id];
        layer.node.setAttribute('data-stack-index', String(index));
        layer.node.classList.toggle('is-hidden', !layer.visible);
        layersRoot.appendChild(layer.node);
      });

      svg.classList.toggle('is-peeled', state.peeled);
      if (peelBtn) {
        peelBtn.setAttribute('aria-pressed', state.peeled ? 'true' : 'false');
        peelBtn.textContent = state.peeled ? 'Stack flat' : 'Peel layers';
      }
      if (heroPeelBtn) {
        heroPeelBtn.textContent = state.peeled ? 'Stack poster flat' : 'Peel the poster';
      }
      updateSelectionOverlay();
    }

    function makeIconSvg(pathD) {
      var icon = document.createElementNS('http://www.w3.org/2000/svg', 'svg');
      icon.setAttribute('width', '14');
      icon.setAttribute('height', '14');
      icon.setAttribute('viewBox', '0 0 16 16');
      icon.setAttribute('fill', 'none');
      icon.setAttribute('aria-hidden', 'true');
      var path = document.createElementNS('http://www.w3.org/2000/svg', 'path');
      path.setAttribute('d', pathD);
      path.setAttribute('stroke', 'currentColor');
      path.setAttribute('stroke-width', '1.6');
      path.setAttribute('stroke-linecap', 'round');
      path.setAttribute('stroke-linejoin', 'round');
      icon.appendChild(path);
      return icon;
    }

    function renderInspector() {
      listEl.innerHTML = '';

      // Display top-to-bottom (frontmost layer first, matching standard design tools)
      var topDown = state.order.slice().reverse();
      var visibleCount = 0;

      topDown.forEach(function (id, displayIdx) {
        var layer = layerMap[id];
        if (layer.visible) visibleCount += 1;

        var li = document.createElement('li');
        li.className = 'layer-row'
          + (state.selectedId === id ? ' is-selected' : '')
          + (!layer.visible ? ' is-hidden' : '');

        var selectBtn = document.createElement('button');
        selectBtn.type = 'button';
        selectBtn.className = 'layer-row__select';
        selectBtn.setAttribute('aria-pressed', state.selectedId === id ? 'true' : 'false');
        selectBtn.addEventListener('click', function () {
          state.selectedId = id;
          renderInspector();
          updateSelectionOverlay();
        });

        var swatch = document.createElement('span');
        swatch.className = 'layer-row__swatch';
        swatch.style.backgroundColor = layer.swatch;
        swatch.setAttribute('aria-hidden', 'true');

        var meta = document.createElement('span');
        meta.className = 'layer-row__meta';

        var nameSpan = document.createElement('span');
        nameSpan.className = 'layer-row__name';
        nameSpan.textContent = layer.name;

        var kindSpan = document.createElement('span');
        kindSpan.className = 'layer-row__kind';
        kindSpan.textContent = layer.kind;

        meta.appendChild(nameSpan);
        meta.appendChild(kindSpan);
        selectBtn.appendChild(swatch);
        selectBtn.appendChild(meta);

        var actions = document.createElement('div');
        actions.className = 'layer-row__actions';

        // Move Up (bring forward in SVG paint order)
        var upBtn = document.createElement('button');
        upBtn.type = 'button';
        upBtn.className = 'icon-btn';
        upBtn.disabled = displayIdx === 0;
        upBtn.setAttribute('aria-label', 'Move ' + layer.name + ' forward');
        upBtn.appendChild(makeIconSvg('M4 10l4-4 4 4'));
        upBtn.addEventListener('click', function () {
          var idx = state.order.indexOf(id);
          if (idx < state.order.length - 1) {
            state.order.splice(idx, 1);
            state.order.splice(idx + 1, 0, id);
            syncSvgDom();
            renderInspector();
          }
        });

        // Move Down (send backward in SVG paint order)
        var downBtn = document.createElement('button');
        downBtn.type = 'button';
        downBtn.className = 'icon-btn';
        downBtn.disabled = displayIdx === topDown.length - 1;
        downBtn.setAttribute('aria-label', 'Move ' + layer.name + ' backward');
        downBtn.appendChild(makeIconSvg('M4 6l4 4 4-4'));
        downBtn.addEventListener('click', function () {
          var idx = state.order.indexOf(id);
          if (idx > 0) {
            state.order.splice(idx, 1);
            state.order.splice(idx - 1, 0, id);
            syncSvgDom();
            renderInspector();
          }
        });

        // Visibility Toggle
        var eyeBtn = document.createElement('button');
        eyeBtn.type = 'button';
        eyeBtn.className = 'icon-btn';
        eyeBtn.setAttribute('aria-pressed', layer.visible ? 'true' : 'false');
        eyeBtn.setAttribute('aria-label', (layer.visible ? 'Hide ' : 'Show ') + layer.name);
        eyeBtn.appendChild(makeIconSvg(
          layer.visible
            ? 'M1.5 8s2.5-4.5 6.5-4.5S14.5 8 14.5 8s-2.5 4.5-6.5 4.5S1.5 8 1.5 8zm6.5 2a2 2 0 1 0 0-4 2 2 0 0 0 0 4z'
            : 'M2 2l12 12M6.5 6.5a2 2 0 0 0 2.8 2.8M3.3 5.2C2.1 6.3 1.5 8 1.5 8s2.5 4.5 6.5 4.5c1.1 0 2.2-.3 3.1-.8M12.7 10.8C13.9 9.7 14.5 8 14.5 8S12 3.5 8 3.5c-.6 0-1.1.1-1.6.2'
        ));
        eyeBtn.addEventListener('click', function () {
          layer.visible = !layer.visible;
          syncSvgDom();
          renderInspector();
        });

        actions.appendChild(upBtn);
        actions.appendChild(downBtn);
        actions.appendChild(eyeBtn);

        li.appendChild(selectBtn);
        li.appendChild(actions);
        listEl.appendChild(li);
      });

      if (countEl) {
        countEl.textContent = visibleCount + ' / ' + state.order.length + ' visible';
      }
    }

    // Direct canvas click selects layer
    Object.keys(layerMap).forEach(function (id) {
      layerMap[id].node.addEventListener('click', function () {
        state.selectedId = id;
        renderInspector();
        updateSelectionOverlay();
      });
    });

    function togglePeel() {
      state.peeled = !state.peeled;
      syncSvgDom();
    }

    if (peelBtn) peelBtn.addEventListener('click', togglePeel);
    if (heroPeelBtn) {
      heroPeelBtn.addEventListener('click', function () {
        togglePeel();
        svg.scrollIntoView({ behavior: 'smooth', block: 'nearest' });
      });
    }

    if (resetBtn) {
      resetBtn.addEventListener('click', function () {
        state.order = initialOrder.slice();
        state.selectedId = 'citrus';
        state.peeled = false;
        Object.keys(layerMap).forEach(function (id) {
          layerMap[id].visible = true;
        });
        syncSvgDom();
        renderInspector();
      });
    }

    syncSvgDom();
    renderInspector();
  }

  /* ------------------------------------------------------------------------
     3. Accessible Google Sign-In Dialog (Exact Contract)
        - Lazy-loads https://accounts.google.com/gsi/client ONLY on open
        - GET /web/auth/config (same-origin) -> { client_id, nonce }
        - google.accounts.id.initialize + renderButton
        - POST /web/auth/google (same-origin) -> 200 redirects to /
     ------------------------------------------------------------------------ */
  function initSignInDialog() {
    var backdrop = document.getElementById('signin-modal');
    if (!backdrop) return;

    var dialog = backdrop.querySelector('[role="dialog"]');
    var closeBtn = document.getElementById('signin-close-btn');
    var loadingEl = document.getElementById('signin-loading');
    var loadingTextEl = document.getElementById('signin-loading-text');
    var gsiContainer = document.getElementById('gsi-button-container');
    var alertEl = document.getElementById('signin-alert');
    var alertTextEl = document.getElementById('signin-alert-text');
    var retryBtn = document.getElementById('signin-retry-btn');

    var lastTrigger = null;
    var gsiScriptPromise = null;
    var activeSessionToken = 0;

    function getFocusableElements() {
      var selector = 'a[href], button:not([disabled]), input:not([disabled]), [tabindex]:not([tabindex="-1"])';
      return Array.prototype.slice.call(dialog.querySelectorAll(selector)).filter(function (el) {
        return !el.hidden && el.offsetParent !== null;
      });
    }

    function setLoading(isLoading, message) {
      if (loadingEl) loadingEl.hidden = !isLoading;
      if (loadingTextEl && message) loadingTextEl.textContent = message;
      if (gsiContainer && isLoading) gsiContainer.hidden = true;
    }

    function clearError() {
      if (alertEl) alertEl.hidden = true;
      if (alertTextEl) alertTextEl.textContent = '';
    }

    function showError(message) {
      setLoading(false);
      if (alertTextEl) alertTextEl.textContent = message;
      if (alertEl) alertEl.hidden = false;
    }

    function loadGsiScript() {
      if (window.google && window.google.accounts && window.google.accounts.id) {
        return Promise.resolve();
      }
      if (gsiScriptPromise) {
        return gsiScriptPromise;
      }

      gsiScriptPromise = new Promise(function (resolve, reject) {
        var existing = document.querySelector('script[data-peel-gsi="true"]');
        if (existing) {
          existing.parentNode.removeChild(existing);
        }

        var script = document.createElement('script');
        script.src = GSI_SCRIPT_URL;
        script.async = true;
        script.defer = true;
        script.setAttribute('data-peel-gsi', 'true');

        script.onload = function () {
          if (window.google && window.google.accounts && window.google.accounts.id) {
            resolve();
          } else {
            gsiScriptPromise = null;
            reject(new Error('GSI_UNAVAILABLE'));
          }
        };

        script.onerror = function () {
          gsiScriptPromise = null;
          reject(new Error('GSI_LOAD_FAILED'));
        };

        document.head.appendChild(script);
      });

      return gsiScriptPromise;
    }

    function fetchAuthConfig() {
      return fetch(AUTH_CONFIG_URL, {
        method: 'GET',
        credentials: 'same-origin',
        headers: { 'Accept': 'application/json' }
      }).then(function (res) {
        if (!res.ok) {
          var err = new Error('CONFIG_HTTP_' + res.status);
          err.status = res.status;
          throw err;
        }
        return res.json();
      }).then(function (data) {
        if (!data || typeof data.client_id !== 'string' || !data.client_id.trim()) {
          throw new Error('CONFIG_INVALID');
        }
        return {
          client_id: data.client_id.trim(),
          nonce: typeof data.nonce === 'string' ? data.nonce : ''
        };
      });
    }

    function handleCredentialResponse(response) {
      if (!response || typeof response.credential !== 'string' || !response.credential) {
        showError('Google did not return a valid sign-in credential. Please try again.');
        return;
      }

      clearError();
      setLoading(true, 'Verifying your beta invitation…');

      fetch(AUTH_GOOGLE_URL, {
        method: 'POST',
        credentials: 'same-origin',
        headers: { 'Content-Type': 'application/json' },
        body: JSON.stringify({ credential: response.credential })
      }).then(function (res) {
        if (res.status === 200) {
          window.location.replace('/');
          return;
        }

        if (res.status === 403) {
          showError("This Google account isn't on the Peel Studio private beta invite list yet.");
          if (gsiContainer) gsiContainer.hidden = false;
          return;
        }

        if (res.status === 401) {
          showError('Your Google sign-in could not be verified. Please try signing in again.');
          if (gsiContainer) gsiContainer.hidden = false;
          return;
        }

        showError('Sign-in failed (HTTP ' + res.status + '). Please try again in a moment.');
        if (gsiContainer) gsiContainer.hidden = false;
      }).catch(function () {
        showError('Network error while contacting Peel Studio. Check your connection and try again.');
        if (gsiContainer) gsiContainer.hidden = false;
      });
    }

    function startSignInFlow() {
      var sessionToken = ++activeSessionToken;
      clearError();
      if (gsiContainer) {
        gsiContainer.innerHTML = '';
        gsiContainer.hidden = true;
      }
      setLoading(true, 'Loading Google Sign-In…');

      Promise.all([fetchAuthConfig(), loadGsiScript()]).then(function (results) {
        if (sessionToken !== activeSessionToken || backdrop.hidden) return;

        var config = results[0];
        var initOptions = {
          client_id: config.client_id,
          callback: handleCredentialResponse,
          ux_mode: 'popup'
        };
        if (config.nonce) {
          initOptions.nonce = config.nonce;
        }

        window.google.accounts.id.initialize(initOptions);

        setLoading(false);
        if (gsiContainer) {
          gsiContainer.hidden = false;
          var btnWidth = Math.min(320, Math.max(220, gsiContainer.clientWidth || 280));
          window.google.accounts.id.renderButton(gsiContainer, {
            type: 'standard',
            theme: 'outline',
            size: 'large',
            text: 'signin_with',
            shape: 'rectangular',
            logo_alignment: 'left',
            width: btnWidth
          });
        }
      }).catch(function (err) {
        if (sessionToken !== activeSessionToken || backdrop.hidden) return;

        var code = err && err.message ? err.message : '';
        if (code === 'GSI_LOAD_FAILED' || code === 'GSI_UNAVAILABLE') {
          showError('Could not load Google Sign-In. Check your connection or content blocker and try again.');
        } else if (code.indexOf('CONFIG_') === 0) {
          showError('Sign-in is temporarily unavailable. Please try again in a moment.');
        } else {
          showError('Unable to start Google Sign-In right now. Check your connection and try again.');
        }
      });
    }

    function openDialog(triggerEl) {
      lastTrigger = triggerEl || document.activeElement;
      backdrop.hidden = false;
      document.body.classList.add('modal-open');
      if (closeBtn) {
        closeBtn.focus();
      } else {
        dialog.focus();
      }
      startSignInFlow();
    }

    function closeDialog() {
      if (backdrop.hidden) return;
      activeSessionToken += 1;
      backdrop.hidden = true;
      document.body.classList.remove('modal-open');
      if (lastTrigger && typeof lastTrigger.focus === 'function') {
        lastTrigger.focus();
      }
      lastTrigger = null;
    }

    document.querySelectorAll('[data-open-signin]').forEach(function (btn) {
      btn.addEventListener('click', function () {
        openDialog(btn);
      });
    });

    if (closeBtn) {
      closeBtn.addEventListener('click', closeDialog);
    }

    if (retryBtn) {
      retryBtn.addEventListener('click', startSignInFlow);
    }

    backdrop.addEventListener('click', function (event) {
      if (event.target === backdrop) {
        closeDialog();
      }
    });

    document.addEventListener('keydown', function (event) {
      if (backdrop.hidden) return;

      if (event.key === 'Escape') {
        event.preventDefault();
        closeDialog();
        return;
      }

      if (event.key === 'Tab') {
        var focusables = getFocusableElements();
        if (focusables.length === 0) {
          event.preventDefault();
          dialog.focus();
          return;
        }
        var first = focusables[0];
        var last = focusables[focusables.length - 1];
        if (event.shiftKey) {
          if (document.activeElement === first || !dialog.contains(document.activeElement)) {
            event.preventDefault();
            last.focus();
          }
        } else if (document.activeElement === last || !dialog.contains(document.activeElement)) {
          event.preventDefault();
          first.focus();
        }
      }
    });
  }

  document.addEventListener('DOMContentLoaded', function () {
    initMobileNav();
    initPosterDemo();
    initSignInDialog();
  });
})();
