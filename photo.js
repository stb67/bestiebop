// On-phone photo helpers: background cut-out and a no-faces check.
// Uses Google's MediaPipe tools, which run entirely on the device.
const BASE = new URL('./vendor/mediapipe/', import.meta.url).href;
let ready = null;

export function prepare() {
  if (!ready) ready = (async () => {
    const mp = await import(BASE + 'vision_bundle.mjs');
    const files = await mp.FilesetResolver.forVisionTasks(BASE + 'wasm');
    const seg = await mp.InteractiveSegmenterLegacy.createFromOptions(files, {
      baseOptions: { modelAssetPath: BASE + 'magic_touch.tflite', delegate: 'CPU' },
      outputCategoryMask: false, outputConfidenceMasks: true
    });
    const face = await mp.FaceDetector.createFromOptions(files, {
      baseOptions: { modelAssetPath: BASE + 'blaze_face_short_range.tflite', delegate: 'CPU' },
      runningMode: 'IMAGE', minDetectionConfidence: 0.6
    });
    return { seg, face };
  })().catch(e => { ready = null; throw e; });
  return ready;
}

// Load a picked file into a canvas, upright, at most `max` px on its long side.
export async function loadPhoto(file, max = 1024) {
  let src;
  try { src = await createImageBitmap(file, { imageOrientation: 'from-image' }); }
  catch (e) {
    src = await new Promise((res, rej) => {
      const u = URL.createObjectURL(file), im = new Image();
      im.onload = () => { URL.revokeObjectURL(u); res(im); };
      im.onerror = () => { URL.revokeObjectURL(u); rej(new Error('That photo couldn’t be read. Try a different one.')); };
      im.src = u;
    });
  }
  const w = src.width, h = src.height, s = Math.min(1, max / Math.max(w, h));
  const c = document.createElement('canvas');
  c.width = Math.round(w * s); c.height = Math.round(h * s);
  c.getContext('2d').drawImage(src, 0, 0, c.width, c.height);
  return c;
}

export function rotate(canvas, dir) {
  const c = document.createElement('canvas');
  c.width = canvas.height; c.height = canvas.width;
  const g = c.getContext('2d');
  g.translate(c.width / 2, c.height / 2);
  g.rotate(dir * Math.PI / 2);
  g.drawImage(canvas, -canvas.width / 2, -canvas.height / 2);
  return c;
}

// Number of faces the detector finds in the photo.
export async function countFaces(canvas) {
  const { face } = await prepare();
  return face.detect(canvas).detections.length;
}

// Cut out the object under point (x, y), given from 0 to 1. Returns a cropped canvas
// with a transparent background, or null if nothing sensible was found.
export async function cutout(canvas, x = 0.5, y = 0.5) {
  const { seg } = await prepare();
  const res = seg.segment(canvas, { keypoint: { x, y } });
  const m = res.confidenceMasks[0], mw = m.width, mh = m.height;
  const conf = m.getAsFloat32Array().slice();
  res.close();
  const W = canvas.width, H = canvas.height;
  const g = canvas.getContext('2d');
  const img = g.getImageData(0, 0, W, H), d = img.data;
  let x0 = W, y0 = H, x1 = -1, y1 = -1, on = 0;
  for (let j = 0; j < H; j++) {
    const mj = Math.min(mh - 1, Math.floor(j * mh / H));
    for (let i = 0; i < W; i++) {
      const v = conf[mj * mw + Math.min(mw - 1, Math.floor(i * mw / W))];
      const a = Math.max(0, Math.min(1, (v - 0.35) / 0.3));
      d[(j * W + i) * 4 + 3] = Math.round(a * 255);
      if (a > 0.5) { on++; if (i < x0) x0 = i; if (i > x1) x1 = i; if (j < y0) y0 = j; if (j > y1) y1 = j; }
    }
  }
  const share = on / (W * H);
  if (x1 < 0 || share < 0.02 || share > 0.97) return null;
  const pad = Math.round(Math.max(x1 - x0, y1 - y0) * 0.04);
  x0 = Math.max(0, x0 - pad); y0 = Math.max(0, y0 - pad); x1 = Math.min(W - 1, x1 + pad); y1 = Math.min(H - 1, y1 + pad);
  const full = document.createElement('canvas');
  full.width = W; full.height = H;
  full.getContext('2d').putImageData(img, 0, 0);
  const out = document.createElement('canvas');
  const cw = x1 - x0 + 1, ch = y1 - y0 + 1, s = Math.min(1, 800 / Math.max(cw, ch));
  out.width = Math.round(cw * s); out.height = Math.round(ch * s);
  out.getContext('2d').drawImage(full, x0, y0, cw, ch, 0, 0, out.width, out.height);
  return out;
}
