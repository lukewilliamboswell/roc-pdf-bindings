// A module Worker for browser.html, written as the README recommends: init
// once, then renderSync each document posted to it. A trap's replacement
// instance is created synchronously, which a Worker may do.

import { init, renderSync } from "/npm/dist/index.js";

const ready = init();
self.onmessage = async (event) => {
  await ready;
  try {
    const pdf = renderSync(event.data.document, event.data.options);
    self.postMessage({ pdf }, { transfer: [pdf.buffer] });
  } catch (error) {
    self.postMessage({ error: `${error.name}: ${error.message}` });
  }
};
