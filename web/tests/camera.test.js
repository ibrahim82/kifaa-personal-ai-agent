// Camera eye-tracking tests: permission gesture, on-device only, i18n parity.
// Run: node --test tests/camera.test.js
"use strict";
const test = require("node:test");
const assert = require("node:assert/strict");
const fs = require("node:fs");
const path = require("node:path");

const html = fs.readFileSync(path.join(__dirname, "..", "index.html"), "utf8");
const privacy = fs.readFileSync(path.join(__dirname, "..", "privacy.html"), "utf8");
const camCode = html.slice(html.indexOf("// --- camera eye tracking"), html.indexOf("// --- settings"));

function keysIn(blockStart, blockEnd) {
  const block = html.slice(html.indexOf(blockStart), html.indexOf(blockEnd));
  return new Set([...block.matchAll(/(?:^|[\s{,])([A-Za-z][A-Za-z0-9]*)\s*:/g)].map((m) => m[1]));
}
const enKeys = keysIn("\n  en: {", "\n  ar: {");
const arBlock = html.slice(html.indexOf("\n  ar: {"));
const arKeys = new Set([...arBlock.matchAll(/(?:^|[\s{,])([A-Za-z][A-Za-z0-9]*)\s*:/g)].map((m) => m[1]));

const CAM_KEYS = ["camMode","camTry","camPrivacy","camStart","camResume","camStop","camCalibrate",
  "camHidePreview","camPreviewLabel","camHint","camStatusOff","camStatusStarting","camStatusLoading",
  "camStatusLooking","camStatusTracking","camStatusLost","camStatusDenied","camStatusNoCamera",
  "camStatusLoadFail","camStatusUnsupported","camCalTitle","camCalLook","camCalDone","camCalSkip","camCalSkipped"];

test("camera mode radio and controls exist in gaze settings", () => {
  for (const id of ['name="gmode" value="camera"', 'id="cam-box"', 'id="cam-video"', 'id="cam-start"',
                    'id="cam-stop"', 'id="cam-calibrate"', 'id="cam-hide-preview"', 'id="cam-status"',
                    'id="gaze-dot"', 'id="cal-overlay"', 'id="gaze-try-btn"'])
    assert.ok(html.includes(id), id);
  assert.ok(html.indexOf('id="cam-box"') > html.indexOf('id="gaze-settings"'));
  // Settings (and the gaze panel) are reachable signed-out: not sign-in gated.
  assert.ok(!html.includes('id="gaze-settings" class="panel signed-only"'));
  assert.ok(html.includes('id="settings-btn"'));
});

test("camera opens only from a user gesture, never on load or from a saved setting", () => {
  assert.equal((html.match(/getUserMedia/g) || []).length, 2); // feature check + the one call
  assert.ok(camCode.includes('navigator.mediaDevices.getUserMedia({ video: { facingMode: "user"'));
  const applyGaze = html.slice(html.indexOf("function applyGaze()"), html.indexOf("function saveGaze()"));
  assert.ok(!applyGaze.includes("getUserMedia") && !applyGaze.includes("startCamera()"),
    "applyGaze (runs on load) must not open the camera");
  assert.ok(html.includes('$("cam-start").addEventListener("click", startCamera)'));
  assert.ok(html.includes('if (gaze.mode === "camera") startCamera();        // this tap is the permission gesture'));
  assert.ok(html.includes("camResume")); // saved mode shows "Tap to turn on camera"
});

test("video never leaves the device: no recording or upload path in camera code", () => {
  for (const bad of ["MediaRecorder", "toDataURL", "captureStream", "sendBeacon", "XMLHttpRequest", "fetch("])
    assert.ok(!camCode.includes(bad), bad);
  assert.ok(html.includes("Your camera stays on this device. Video is never uploaded or recorded"));
  assert.ok(privacy.includes("never uploaded, recorded or stored"));
  assert.ok(privacy.includes("تتبع العين بالكاميرا"));
});

test("MediaPipe loads lazily, only when camera mode is started", () => {
  assert.ok(camCode.includes('await import("https://cdn.jsdelivr.net/npm/@mediapipe/tasks-vision'));
  assert.ok(camCode.includes("FaceLandmarker.createFromOptions"));
  assert.ok(!html.slice(0, html.indexOf("// --- camera eye tracking")).includes("tasks-vision"),
    "no MediaPipe reference before the lazy loader");
  assert.ok(camCode.includes("eye(468,") && camCode.includes("eye(473,")); // iris landmarks
});

test("stop stops every track; leaving camera mode stops the camera", () => {
  assert.ok(camCode.includes("cam.stream.getTracks().forEach((tr) => tr.stop())"));
  assert.ok(html.includes('if (gaze.mode !== "camera" && cam.stream) stopCamera()'));
  assert.ok(html.includes('$("cam-stop").addEventListener("click", stopCamera)'));
});

test("calibration: 5 points, skip, stored on device only", () => {
  assert.ok(camCode.includes("CAL_POINTS = [[0.5, 0.5], [0.08, 0.12], [0.92, 0.12], [0.08, 0.88], [0.92, 0.88]]"));
  assert.ok(camCode.includes('localStorage.setItem("kifaa-gaze-cal"'));
  assert.ok(html.includes('$("cal-skip").addEventListener("click", () => endCalibration(true))'));
  assert.ok(html.includes("if (gz.calibrating) return null")); // calibration looks choose nothing
});

test("camera gaze reuses dwell logic with longer dwell on important buttons", () => {
  assert.ok(camCode.includes("dwellMove(cam.smooth.x, cam.smooth.y)"));
  assert.ok(html.includes("gaze.dwell * (isSlow(n) ? 1.6 : 1)"));
  assert.ok(html.includes('gaze.mode !== "dwell" && gaze.mode !== "camera"')); // pause float + dwell opts
});

test("camera i18n keys exist in both English and Arabic", () => {
  for (const k of CAM_KEYS) {
    assert.ok(enKeys.has(k), "en missing " + k);
    assert.ok(arKeys.has(k), "ar missing " + k);
  }
});

test("paused gaze button keeps readable text on the calm theme", () => {
  const fs = require("node:fs"), path = require("node:path");
  const page = fs.readFileSync(path.join(__dirname, "..", "index.html"), "utf8");
  const calm = page.slice(page.indexOf("/* Calm theme (2026-12)"), page.indexOf("</style>"));
  assert.ok(/\.gaze-float button\[aria-pressed="true"\]\s*{[^}]*background:\s*var\(--accent\)[^}]*color:\s*var\(--accent-ink\)/.test(calm),
    "Resume gaze uses navy with its own text colour, not white on gold");
  assert.ok(/html\.gaze button\.cta-quiet\s*{\s*min-height:\s*60px/.test(calm), "quiet links grow to 60px in gaze mode");
});

test("dwell ring stays visible over navy buttons", () => {
  const fs = require("node:fs"), path = require("node:path");
  const page = fs.readFileSync(path.join(__dirname, "..", "index.html"), "utf8");
  const calm = page.slice(page.indexOf("/* Calm theme (2026-12)"), page.indexOf("</style>"));
  const ring = calm.slice(calm.lastIndexOf(".dwell-ring {"));
  assert.ok(/border:\s*2px solid var\(--card\)/.test(ring), "light outer edge");
  assert.ok(ring.includes("conic-gradient(var(--accent) calc(var(--p, 0) * 1turn), var(--card) 0)"), "solid light track behind the navy progress");
});

test("switch scanning reads a button's name and description as separate words", () => {
  const fs = require("node:fs"), path = require("node:path");
  const page = fs.readFileSync(path.join(__dirname, "..", "index.html"), "utf8");
  const fn = page.slice(page.indexOf("function nodeText(n)"), page.indexOf("function groupName("));
  assert.ok(/querySelectorAll\("\*"\)\.forEach\(\(x\) => x\.append\(" "\)\)/.test(fn), "spaces between child spans");
  assert.ok(fn.indexOf('x.append(" ")') < fn.indexOf("textContent"), "spaces are added before the text is read");
});
