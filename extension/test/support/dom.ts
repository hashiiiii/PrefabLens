import { test } from "@playwright/test";
import { JSDOM } from "jsdom";

export function useDom() {
  const nodeEvent = globalThis.Event;

  test.beforeEach(() => {
    // Event dispatch and instanceof checks require constructors from the document's own realm.
    const { window } = new JSDOM();
    Object.assign(globalThis, { document: window.document, Event: window.Event, HTMLElement: window.HTMLElement });
  });

  test.afterEach(() => {
    // Playwright can reuse this worker for tests that expect Node's globals.
    document.defaultView?.close();
    globalThis.Event = nodeEvent;
    Reflect.deleteProperty(globalThis, "document");
    Reflect.deleteProperty(globalThis, "HTMLElement");
  });
}
