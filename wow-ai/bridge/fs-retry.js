'use strict';
// On Windows a reader, indexer or antivirus scan can hold a file open for a
// moment. Replacing it then fails with EPERM, EBUSY or EACCES. Retry for a
// short, bounded time so one locked file cannot stop the bridge.
const fs = require('fs');

const RETRYABLE = new Set(['EPERM', 'EBUSY', 'EACCES']);
const pause = new Int32Array(new SharedArrayBuffer(4));

function sleep(ms) { Atomics.wait(pause, 0, 0, ms); }

function renameSync(from, to, attempts = 12) {
  for (let attempt = 1; ; attempt++) {
    try { return fs.renameSync(from, to); }
    catch (err) {
      if (!RETRYABLE.has(err && err.code) || attempt >= attempts) throw err;
      sleep(Math.min(250, 25 * attempt));   // at most ~1.6 s in all
    }
  }
}

// Keep an append-only log bounded: past maxBytes the current file becomes
// <file>.1 (replacing the older one) and a new file starts.
function appendBounded(file, text, maxBytes = 2 * 1024 * 1024) {
  try {
    if (fs.statSync(file).size + Buffer.byteLength(text) > maxBytes) {
      fs.rmSync(file + '.1', { force: true });
      fs.renameSync(file, file + '.1');
    }
  } catch {}
  fs.appendFileSync(file, text);
}

module.exports = { renameSync, appendBounded, RETRYABLE };
