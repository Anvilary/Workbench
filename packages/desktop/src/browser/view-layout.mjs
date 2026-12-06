/**
 * Native view attachment and layout.
 *
 * Owns which native views are attached to the window, their bounds and the
 * focus bookkeeping that goes with them. The views themselves and their
 * lifecycle belong to the BrowserViewController, which creates this module and
 * gives it the shared state.
 */

import { nativeBoundsForRect } from '../../policy.mjs';

export function createViewLayout({ win, send, state }) {
  const { views, attachedViews, lastAccessedAt } = state;

  /** False while the window is minimized or hidden, so its views must stay throttled. */
  function windowPresenting() {
    if (win.isMinimized()) return false;
    return typeof win.isVisible !== 'function' || win.isVisible();
  }

  function hideAll() {
    for (const [id, view] of attachedViews) {
      if (!win.isDestroyed() && !view.webContents.isDestroyed()) {
        try { win.contentView.removeChildView(view); } catch {}
        try { view.setVisible(false); } catch {}
        try { view.webContents.setBackgroundThrottling(true); } catch {}
      }
    }
    attachedViews.clear();
  }

  function hide(id) {
    if (id) {
      const view = attachedViews.get(id);
      if (view) {
        if (!win.isDestroyed() && !view.webContents.isDestroyed()) {
          try { win.contentView.removeChildView(view); } catch {}
          try { view.setVisible(false); } catch {}
          try { view.webContents.setBackgroundThrottling(true); } catch {}
        }
        attachedViews.delete(id);
      }
    } else {
      hideAll();
    }
  }


  function invalidate() { hideAll(); send({ type: 'layout-needed' }); }

  /** Centralized multi-WebContentsView layout coordinator (atomic reconciliation). */
  function applyLayout(command) {
    const focusedId = 'focusedId' in command ? command.focusedId : command.id ?? null;
    if (focusedId) lastAccessedAt.set(focusedId, Date.now());
    const focusChanged = focusedId !== state.layoutFocusedId;
    const interactiveOverlay = command.interactiveOverlay !== false;
    const shellFocused = command.shellFocused === true;
    state.layoutFocusedId = focusedId;
    if (focusChanged) state.reportedFocusedId = focusedId;
    if (focusChanged || shellFocused) {
      state.occludedFocusedViewId = null;
    }
    const targetViews = Array.isArray(command.views)
      ? command.views
      : (command.id && command.bounds ? [{ id: command.id, bounds: command.bounds }] : []);
    const targetIds = new Set(targetViews.map(v => v.id));

    for (const item of targetViews) {
      lastAccessedAt.set(item.id, Date.now());
    }

    const focusedChildEntry = [...attachedViews.entries()].find(
      ([, v]) => !v.webContents.isDestroyed() && typeof v.webContents.isFocused === 'function' && v.webContents.isFocused(),
    );
    const focusedChildId = focusedChildEntry?.[0] ?? null;
    const childDetaching = focusedChildId !== null && !targetIds.has(focusedChildId);
    if (childDetaching && !focusChanged && focusedChildId === focusedId && !shellFocused) {
      state.occludedFocusedViewId = focusedChildId;
    }

    // Only transfer focus back to the main window on an intentional focus change or
    // interactive overlay; passive occlusion (such as a toast) must not steal focus.
    const shouldRestoreWindowFocus =
      focusedChildId !== null &&
      (focusChanged || (childDetaching && interactiveOverlay));
    const restoreWindowFocus = () => {
      if (shouldRestoreWindowFocus && windowPresenting() && !win.isDestroyed() && win.webContents && !win.webContents.isDestroyed() && typeof win.webContents.focus === 'function') {
        win.webContents.focus();
      }
    };

    // A minimized or hidden window must not keep attached renderers unthrottled:
    // hideAll detaches them and turns background throttling back on. The shell gets a
    // fresh layout on restore or show, which reattaches and unthrottles them.
    if (!windowPresenting() || targetViews.length === 0) {
      hideAll();
      restoreWindowFocus();
      return;
    }

    const contentSize = win.getContentSize();
    const zoom = win.webContents.getZoomFactor();

    // 1. Detach views no longer visible
    for (const [attachedId, attachedView] of [...attachedViews.entries()]) {
      if (!targetIds.has(attachedId)) {
        win.contentView.removeChildView(attachedView);
        attachedView.setVisible(false);
        if (!attachedView.webContents.isDestroyed()) {
          try { attachedView.webContents.setBackgroundThrottling(true); } catch {}
        }
        attachedViews.delete(attachedId);
      }
    }

    // 2. Attach and update bounds for visible views
    const reattachedIds = new Set();
    for (const item of targetViews) {
      const view = views.get(item.id);
      if (!view || view.webContents.isDestroyed()) continue;

      const bounds = nativeBoundsForRect(item.bounds, command.viewport, contentSize, zoom);
      if (!bounds) continue;

      const wasAttached = attachedViews.has(item.id);
      if (!wasAttached) {
        win.contentView.addChildView(view);
        attachedViews.set(item.id, view);
        reattachedIds.add(item.id);
      }

      view.setBounds(bounds);
      view.setVisible(true);
      try { view.webContents.setBackgroundThrottling(false); } catch {}
      if (!wasAttached) {
        try { view.webContents.invalidate(); } catch {}
      }
    }

    // Geometry updates must preserve focus; reattaching an occluded view restores its focus
    // unless the user moved to another target or focused a shell control.
    if (focusedId && attachedViews.has(focusedId)) {
      const focusedView = attachedViews.get(focusedId);
      const restoreOccludedFocus =
        reattachedIds.has(focusedId) &&
        state.occludedFocusedViewId === focusedId &&
        !shellFocused;
      if (restoreOccludedFocus) {
        state.occludedFocusedViewId = null;
      }
      if (focusedView && !focusedView.webContents.isDestroyed()) {
        try { focusedView.webContents.invalidate(); } catch {}
        if ((focusChanged || restoreOccludedFocus) && !focusedView.webContents.isFocused()) {
          focusedView.webContents.focus();
        }
      }
    } else {
      restoreWindowFocus();
    }
  }

  return { hide, hideAll, invalidate, applyLayout, windowPresenting };
}
