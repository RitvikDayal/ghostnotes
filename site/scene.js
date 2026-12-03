import * as THREE from 'three';
import { EffectComposer } from 'three/addons/postprocessing/EffectComposer.js';
import { RenderPass } from 'three/addons/postprocessing/RenderPass.js';
import { UnrealBloomPass } from 'three/addons/postprocessing/UnrealBloomPass.js';
import { OutputPass } from 'three/addons/postprocessing/OutputPass.js';
import { progress, motion } from './scroll.js';

const canvas = document.getElementById('gl');
const small = innerWidth < 820;
let renderer;
try {
  renderer = new THREE.WebGLRenderer({ canvas, antialias: false, powerPreference: 'high-performance' });
} catch (e) {
  document.body.classList.add('no-gl');
  throw e;
}
renderer.setPixelRatio(Math.min(devicePixelRatio, small ? 1.5 : 1.75));
renderer.setSize(innerWidth, innerHeight, false);
const INK = new THREE.Color().setRGB(0.0015, 0.0021, 0.004, THREE.LinearSRGBColorSpace); // #05070d in linear, for fog
// three writes the clear colour sRGB-encoded into the composer's linear target and OutputPass encodes again;
// pre-divide by the sRGB linear-segment slope so the page background lands on #05070d (measured, r170).
const CLEAR = INK.clone().multiplyScalar(1 / 12.92);
renderer.setClearColor(CLEAR, 1);

const scene = new THREE.Scene();
scene.fog = new THREE.FogExp2(INK, 0.045);
const camera = new THREE.PerspectiveCamera(48, innerWidth / innerHeight, 0.05, 200);

const composer = new EffectComposer(renderer);
composer.addPass(new RenderPass(scene, camera));
const bloom = new UnrealBloomPass(new THREE.Vector2(innerWidth / 2, innerHeight / 2), small ? 0.6 : 0.85, 0.4, 0.85); // high threshold: bright particles fed through the short blur kernels turned into squares
composer.addPass(bloom);
composer.addPass(new OutputPass());

const NOISE = /* glsl */`
float h3(vec3 p){ p = fract(p*0.3183099 + .1); p *= 17.0; return fract(p.x*p.y*p.z*(p.x+p.y+p.z)); }
float vnoise(vec3 x){
  vec3 i = floor(x), f = fract(x); f = f*f*(3.0-2.0*f);
  return mix(mix(mix(h3(i+vec3(0,0,0)),h3(i+vec3(1,0,0)),f.x), mix(h3(i+vec3(0,1,0)),h3(i+vec3(1,1,0)),f.x),f.y),
             mix(mix(h3(i+vec3(0,0,1)),h3(i+vec3(1,0,1)),f.x), mix(h3(i+vec3(0,1,1)),h3(i+vec3(1,1,1)),f.x),f.y), f.z);
}`;

// ---------------------------------------------------------------- story keyframes
// One entry per <section class="act">: camera, look target, ghost pose, particle formation + anchor.
// Formations: 0 orbit ghost · 1 stereo ears · 2 pipeline tunnel · 3 speaker clusters
//             4 slide dust · 5 cloud · 6 note card · 7 wide cloud
const V = (x, y, z) => new THREE.Vector3(x, y, z);
const ACTS = [
  { cam: V(0, 0.2, 6.4), look: V(0.7, 0.1, 0), ghost: V(1.7, 0.05, 0), gs: 1.0, form: 0, anchor: 'ghost' },
  { cam: V(0.3, 0.35, 6.6), look: V(0, 0, 0), ghost: V(-2.6, 0, 0), gs: 0.8, form: 1, anchor: 'ghost' },
  { cam: V(0, 0, 1.6), camEnd: V(0, 0, -27), look: V(0, 0, -12), lookEnd: V(0, 0, -40),
    ghost: V(0.95, -0.45, -1.8), ghostEnd: V(0.95, -0.45, -24.5), gs: 0.42, form: 2, anchor: V(0, 0, 0), linear: true },
  { cam: V(-1.0, 0.25, -27.6), look: V(-1.0, 0, -34), ghost: V(-5.3, 1.7, -36.5), gs: 0.5, form: 3, anchor: V(-3.3, 0, -34) },
  { cam: V(0.9, 0.2, -38), look: V(0.9, 0, -46), ghost: V(6.4, -2.7, -45), gs: 0.45, form: 4, anchor: V(3.75, 0, -46) },
  { cam: V(0, 2.4, -49), look: V(0, 5.6, -58), ghost: V(0, 5.6, -58), gs: 1.5, form: 5, anchor: V(0, 5.6, -58), dissolve: 0.42 },
  { cam: V(0.6, 0.1, -58.5), look: V(0.6, 0, -66), ghost: V(-5.8, 2.3, -67.5), gs: 0.45, form: 6, anchor: V(-1.35, 0, -66) },
  { cam: V(1.1, 0.2, -68.6), look: V(1.4, 0, -74), ghost: V(1.6, 0, -74), gs: 1.15, form: 0, anchor: 'ghost', pulseDissolve: true },
  { cam: V(0, 11, -47), look: V(0, -1, -64), ghost: V(0, 0.5, -63), gs: 1.2, form: 7, anchor: V(0, 0, -60) },
  { cam: V(0, 0.4, -77), look: V(0, 1.4, -85), ghost: V(0, 3.0, -86), gs: 1.1, form: 0, anchor: 'ghost' },
];
if (small) Object.assign(ACTS[0], { ghost: V(0.9, -1.9, 0), gs: 0.6 }); // phones: keep the ghost below the hero copy
const ease = (x) => x * x * (3 - 2 * x);
const hold = (f) => ease(THREE.MathUtils.clamp((f - 0.55) / 0.45, 0, 1)); // sit still, then travel
const actPose = (a, f) => ({
  cam: a.camEnd ? a.cam.clone().lerp(a.camEnd, f) : a.cam,
  look: a.lookEnd ? a.look.clone().lerp(a.lookEnd, f) : a.look,
  ghost: a.ghostEnd ? a.ghost.clone().lerp(a.ghostEnd, f) : a.ghost,
});

// ---------------------------------------------------------------- the ghost
const prof = [];
for (let i = 0; i <= 14; i++) { const t = (i / 14) * Math.PI / 2; prof.push(new THREE.Vector2(Math.sin(t) * 0.78 + 0.0001, 0.25 + Math.cos(t) * 0.78)); }
[[0.8, 0], [0.83, -0.4], [0.88, -0.75], [0.94, -1.02]].forEach(([x, y]) => prof.push(new THREE.Vector2(x, y)));
const ghostMat = new THREE.ShaderMaterial({
  transparent: true, depthWrite: false, side: THREE.DoubleSide,
  uniforms: { uTime: { value: 0 }, uDissolve: { value: 0 }, uOpacity: { value: 1 } },
  vertexShader: /* glsl */`
    uniform float uTime; varying vec3 vN; varying vec3 vView; varying vec3 vPos;
    void main(){
      vec3 p = position;
      float hem = 1.0 - smoothstep(-1.0, -0.1, p.y);
      float ang = atan(p.z, p.x);
      p.y += sin(ang*7.0 + uTime*2.2) * 0.1 * hem;
      p.xz *= 1.0 + hem*0.2 + sin(ang*3.0 + uTime*1.3) * 0.05 * hem;
      vPos = position;
      vec4 mv = modelViewMatrix * vec4(p, 1.0);
      vView = -mv.xyz; vN = normalMatrix * normal;
      gl_Position = projectionMatrix * mv;
    }`,
  fragmentShader: /* glsl */`
    uniform float uTime; uniform float uDissolve; uniform float uOpacity;
    varying vec3 vN; varying vec3 vView; varying vec3 vPos;
    ${NOISE}
    void main(){
      float n = vnoise(vPos*3.2 + vec3(0.0, uTime*0.15, 0.0))*0.7 + vnoise(vPos*8.0)*0.3;
      if (n < uDissolve) discard;
      float on = step(0.001, uDissolve);
      float edge = (1.0 - smoothstep(0.0, 0.07, n - uDissolve)) * on;
      float fr = pow(1.0 - abs(dot(normalize(vN), normalize(vView))), 2.0);
      vec3 col = mix(vec3(0.35, 0.55, 0.85)*0.35, vec3(0.93, 0.97, 1.0), fr);
      float a = (0.09 + fr*0.85) * smoothstep(-1.12, -0.72, vPos.y);
      col += vec3(0.4, 0.85, 1.0) * edge * 2.5;
      a = max(a, edge);
      gl_FragColor = vec4(pow(col, vec3(2.2)), a * uOpacity);
    }`,
});
const ghost = new THREE.Group();
const ghostBody = new THREE.Mesh(new THREE.LatheGeometry(prof, 72), ghostMat);
ghostBody.renderOrder = 2;
ghost.add(ghostBody);
const eyeMat = new THREE.MeshBasicMaterial({ color: 0x020409, transparent: true, depthWrite: false });
const eyes = [-0.24, 0.24].map((x) => {
  const e = new THREE.Mesh(new THREE.SphereGeometry(0.085, 20, 14), eyeMat);
  e.scale.set(0.9, 1.35, 0.4); e.position.set(x, 0.5, 0.72); e.renderOrder = 3; ghost.add(e); return e;
});

// headphones: children of the ghost group, so they follow it everywhere; cups match the ears scene
// (viewer-left = cyan = everyone else, viewer-right = green = you)
const phoneMats = [];
const pm = (o) => { const m = new THREE.MeshStandardMaterial({ transparent: true, ...o }); phoneMats.push(m); return m; };
const shell = pm({ color: 0x1b2130, roughness: 0.35, metalness: 0.6 });
const cushion = pm({ color: 0x0b0e15, roughness: 0.9 });
const band = new THREE.Mesh(new THREE.TorusGeometry(0.83, 0.05, 14, 64, Math.PI), shell);
band.position.y = 0.3;
const phones = new THREE.Group();
phones.add(band);
[[-1, 0x64d2ff], [1, 0x30d158]].forEach(([side, accent]) => {
  const cup = new THREE.Mesh(new THREE.CylinderGeometry(0.22, 0.22, 0.14, 40), shell);
  const pad = new THREE.Mesh(new THREE.CylinderGeometry(0.2, 0.18, 0.06, 40), cushion);
  const ring = new THREE.Mesh(new THREE.TorusGeometry(0.15, 0.018, 10, 40), pm({ color: accent, emissive: accent, emissiveIntensity: 1.6 }));
  const yoke = new THREE.Mesh(new THREE.BoxGeometry(0.05, 0.16, 0.08), shell);
  [cup, pad].forEach((m) => { m.rotation.z = Math.PI / 2; });
  cup.position.set(side * 0.9, 0.3, 0);
  pad.position.set(side * 0.8, 0.3, 0);
  ring.rotation.y = Math.PI / 2; ring.position.set(side * 0.975, 0.3, 0);
  yoke.position.set(side * 0.86, 0.48, 0);
  phones.add(cup, pad, ring, yoke);
});
phones.traverse((o) => { o.renderOrder = 3; });
ghost.add(phones);
scene.add(new THREE.HemisphereLight(0xcfe6ff, 0x0a0d18, 1.4)); // only the headphones use lit materials
const key = new THREE.DirectionalLight(0xffffff, 2.2); key.position.set(2, 3, 4); scene.add(key);
scene.add(ghost);

// ---------------------------------------------------------------- sound particles
const N = small ? 3800 : 9000;
const seed = new Float32Array(N * 4), ch = new Float32Array(N), sph = new Float32Array(N * 3);
for (let i = 0; i < N; i++) {
  for (let k = 0; k < 4; k++) seed[i * 4 + k] = Math.random();
  ch[i] = Math.random() < 0.62 ? 0 : 1; // 0 = them (system audio, left), 1 = you (mic, right)
  const u = Math.random() * 2 - 1, th = Math.random() * Math.PI * 2, r = Math.cbrt(Math.random());
  sph[i * 3] = Math.sqrt(1 - u * u) * Math.cos(th) * r; sph[i * 3 + 1] = u * r; sph[i * 3 + 2] = Math.sqrt(1 - u * u) * Math.sin(th) * r;
}
const pGeo = new THREE.BufferGeometry();
pGeo.setAttribute('position', new THREE.BufferAttribute(new Float32Array(N * 3), 3));
pGeo.setAttribute('aSeed', new THREE.BufferAttribute(seed, 4));
pGeo.setAttribute('aCh', new THREE.BufferAttribute(ch, 1));
pGeo.setAttribute('aSph', new THREE.BufferAttribute(sph, 3));
const pMat = new THREE.ShaderMaterial({
  transparent: true, depthWrite: false, blending: THREE.AdditiveBlending,
  uniforms: {
    uTime: { value: 0 }, uA: { value: 0 }, uB: { value: 0 }, uMix: { value: 0 },
    uCA: { value: V(0, 0, 0) }, uCB: { value: V(0, 0, 0) }, uSize: { value: small ? 26 : 22 },
    uPix: { value: renderer.getPixelRatio() }, uFade: { value: 1 },
  },
  vertexShader: /* glsl */`
    attribute vec4 aSeed; attribute float aCh; attribute vec3 aSph;
    uniform float uTime, uA, uB, uMix, uSize, uPix, uFade; uniform vec3 uCA, uCB;
    varying vec3 vCol; varying float vAlpha;
    const vec3 THEM = vec3(0.39, 0.82, 1.0), YOU = vec3(0.19, 0.82, 0.35);
    const vec3 SB = vec3(0.75, 0.35, 0.95), SC = vec3(1.0, 0.84, 0.04), MIST = vec3(0.9, 0.95, 1.0);
    vec2 rot(vec2 v, float a){ float c = cos(a), s = sin(a); return vec2(c*v.x - s*v.y, s*v.x + c*v.y); }
    // returns position; spk = how much speaker colour shows; wht = fade to "text" white
    vec3 form(float id, vec3 c, out float spk, out float wht){
      spk = 0.0; wht = 0.0;
      float k = aCh > 0.5 ? 3.0 : floor(aSeed.w*3.0);
      if (id < 0.5) {                      // orbit the ghost: two crossing rings of sound
        float dir = aCh > 0.5 ? -1.0 : 1.0;
        float a = aSeed.x*6.2832 + uTime*(0.22 + aSeed.w*0.18)*dir;
        float r = 1.35 + aSeed.y*0.95;
        vec3 p = vec3(cos(a)*r, (aSeed.z - 0.5)*0.9 + 0.22*sin(a*2.0 + uTime + aSeed.w*6.0), sin(a)*r);
        p.xy = rot(p.xy, dir*0.38);
        return c + p;
      } else if (id < 1.5) {               // stereo: them stream out the left ear, you the right
        float side = aCh > 0.5 ? 1.0 : -1.0;
        float u = aSeed.x;
        float env = sin(u*3.1416) * (0.6 + 0.4*sin(uTime*1.3 + u*4.0 + side));
        float amp = env * (0.3 + 0.7*abs(sin(u*23.0 - uTime*2.6*side) * sin(u*7.0 + uTime)));
        return c + vec3(side*(0.95 + u*2.2), (aSeed.y*2.0 - 1.0)*amp*0.85, (aSeed.z - 0.5)*0.3);
      } else if (id < 2.5) {               // the six rooms: a stream flowing down the tunnel
        float z = mix(-0.5, -29.0, fract(aSeed.x + uTime*0.03));
        float a = aSeed.z*6.2832 + uTime*0.35 + z*0.12;
        float r = 0.1 + aSeed.y*0.8;
        spk = 1.0 - smoothstep(-13.6, -12.6, z);   // past "diarize": voices take their own colours
        wht = 1.0 - smoothstep(-25.5, -20.5, z);   // past "summarize" and "format": becomes text
        return vec3(cos(a)*r, sin(a)*r, z);
      } else if (id < 3.5) {               // voices: A, B, C and you
        spk = 1.0;
        vec3 o = vec3(-1.575 + k*1.05, k > 2.5 ? -0.35 : 0.15*sin(k*2.1), 0.0);
        return c + o + aSph*(0.42 + 0.05*sin(uTime*2.0 + k*1.7));
      } else if (id < 4.5) {               // slides: thin dust drifting between the panes
        spk = 0.4; wht = 0.5;
        return c + (aSeed.xyz - 0.5)*vec3(9.0, 6.0, 4.0) + vec3(0.0, sin(uTime*0.3 + aSeed.w*9.0)*0.2, 0.0);
      } else if (id < 5.5) {               // invisible: a slow vapour
        wht = 0.35;
        vec3 p = aSph*(1.7 + aSeed.y*2.4); p.xz = rot(p.xz, uTime*0.05);
        return c + p;
      } else if (id < 6.5) {               // the note: dust settles onto the page
        wht = 0.85; spk = 0.3;
        return c + vec3((aSeed.x - 0.5)*3.5, (aSeed.y - 0.5)*4.5, 0.08 + (aSeed.z - 0.5)*0.06);
      }
      wht = 0.25;                          // wide: the whole path as a nebula
      vec3 p = aSph*(4.0 + aSeed.y*8.0); p.xz = rot(p.xz, uTime*0.02); p.y *= 0.35;
      return c + p;
    }
    void main(){
      float s1, w1, s2, w2;
      vec3 p1 = form(uA, uCA, s1, w1), p2 = form(uB, uCB, s2, w2);
      float m = clamp(uMix + (aSeed.w - 0.5)*0.25*uMix*(1.0 - uMix)*4.0, 0.0, 1.0); // stagger
      vec3 p = mix(p1, p2, m);
      float spk = mix(s1, s2, m), wht = mix(w1, w2, m);
      float k = aCh > 0.5 ? 3.0 : floor(aSeed.w*3.0);
      vec3 base = aCh > 0.5 ? YOU : THEM;
      vec3 sc = k > 2.5 ? YOU : (k < 0.5 ? THEM : (k < 1.5 ? SB : SC));
      vCol = mix(mix(base, sc, spk), MIST, wht);
      vCol = pow(vCol, vec3(2.2)) * (1.0 + aSeed.y*0.35);
      vec4 mv = modelViewMatrix * vec4(p, 1.0);
      float d = -mv.z;
      vAlpha = 0.75 * uFade * smoothstep(0.15, 1.1, d) * clamp(1.0 - (d - 16.0)/22.0, 0.0, 1.0);
      gl_PointSize = uSize * (0.55 + aSeed.w*0.9) * uPix / max(d, 0.3);
      gl_Position = projectionMatrix * mv;
    }`,
  fragmentShader: /* glsl */`
    varying vec3 vCol; varying float vAlpha;
    void main(){
      float d = length(gl_PointCoord - 0.5);
      float a = 1.0 - smoothstep(0.0, 0.5, d);
      gl_FragColor = vec4(vCol, a*a*vAlpha);
    }`,
});
const particles = new THREE.Points(pGeo, pMat);
particles.frustumCulled = false;
scene.add(particles);

// faint motes along the whole path so the dark never feels empty
const MOTES = small ? 700 : 1600;
const mpos = new Float32Array(MOTES * 3);
for (let i = 0; i < MOTES; i++) { mpos[i * 3] = (Math.random() - 0.5) * 30; mpos[i * 3 + 1] = (Math.random() - 0.5) * 18; mpos[i * 3 + 2] = 8 - Math.random() * 100; }
const motesGeo = new THREE.BufferGeometry(); motesGeo.setAttribute('position', new THREE.BufferAttribute(mpos, 3));
const motes = new THREE.Points(motesGeo, new THREE.PointsMaterial({ color: 0x6f86b3, size: 1.6, sizeAttenuation: false, transparent: true, opacity: 0.55, depthWrite: false, blending: THREE.AdditiveBlending }));
scene.add(motes);

// ---------------------------------------------------------------- canvas helpers
const FONT = `"Segoe UI", -apple-system, BlinkMacSystemFont, system-ui, sans-serif`;
const MONO = `ui-monospace, "SF Mono", "Cascadia Code", Consolas, monospace`;
const SERIF = `"Iowan Old Style", "Palatino Linotype", Palatino, Georgia, serif`;
function canvasTex(w, h, draw) {
  const c = document.createElement('canvas'); c.width = w; c.height = h;
  draw(c.getContext('2d'), w, h);
  const t = new THREE.CanvasTexture(c); t.colorSpace = THREE.SRGBColorSpace; t.anisotropy = 4; return t;
}
function label(text, { color = '#64d2ff', size = 44, font = MONO, w = 512, h = 128, scale = 1 } = {}) {
  const tex = canvasTex(w, h, (g) => { g.font = `500 ${size}px ${font}`; g.fillStyle = color; g.textBaseline = 'middle'; g.fillText(text, 8, h / 2); });
  const s = new THREE.Sprite(new THREE.SpriteMaterial({ map: tex, transparent: true, depthWrite: false, fog: false }));
  s.scale.set(scale * w / h * 0.4, scale * 0.4, 1); s.center.set(0, 0.5);
  return s;
}

// ---------------------------------------------------------------- the six rooms
const STAGES = ['split', 'asr', 'diarize', 'merge', 'summarize', 'format'];
const ringZ = STAGES.map((_, i) => -5 - i * 4);
const rings = STAGES.map((name, i) => {
  const g = new THREE.Group(); g.position.z = ringZ[i];
  const ring = new THREE.Mesh(new THREE.TorusGeometry(1.25, 0.014, 12, 180),
    new THREE.MeshBasicMaterial({ color: i >= 4 ? 0xdff3ff : i >= 2 ? 0xbf9cff : 0x64d2ff, transparent: true, depthWrite: false, blending: THREE.AdditiveBlending }));
  const halo = new THREE.Mesh(new THREE.RingGeometry(1.0, 1.25, 96),
    new THREE.MeshBasicMaterial({ color: 0x64d2ff, transparent: true, opacity: 0.05, depthWrite: false, side: THREE.DoubleSide, blending: THREE.AdditiveBlending }));
  const tag = label(`0${i + 1}  ${name}`, { color: '#cfeeff', scale: 0.55 });
  tag.position.set(0.95, 1.05, 0);
  g.add(ring, halo, tag); scene.add(g);
  return { g, ring, halo, tag };
});

// ---------------------------------------------------------------- voices
const VOICES = [['Speaker A', 'Maya Patel', '#64d2ff'], ['Speaker B', 'Alex Chen', '#bf5af2'], ['Speaker C', 'Speaker C', '#ffd60a'], ['You · right ear', 'You · right ear', '#30d158']];
const voiceTags = VOICES.map(([a, b, col], k) => {
  const pos = V(-3.3 - 1.575 + k * 1.05 - 0.4, (k === 3 ? -0.35 : 0.15 * Math.sin(k * 2.1)) - 0.75, -34);
  const before = label(a, { color: col, font: FONT, size: 40, scale: 1.0 }); before.position.copy(pos);
  const after = label(b, { color: col, font: FONT, size: 40, scale: 1.0 }); after.position.copy(pos);
  scene.add(before, after); return { before, after, renamed: a !== b };
});

// ---------------------------------------------------------------- key moments
const SLIDES = [
  { title: 'Q3 roadmap', lines: ['Ship 1.4 after the memory fix', 'Pricing page in October'], keep: '00:04:12 · kept' },
  { title: 'Q3 roadmap', lines: ['(scrolling…)'], skip: 'never held still', blur: true },
  { title: 'p95 latency', chart: true, keep: '00:11:47 · kept' },
  { title: '', faces: true, skip: 'no words on screen' },
  { title: 'Release 1.4 checklist', lines: ['☑ memory fix', '☐ release notes — Maya', '☐ changelog'], keep: '00:19:03 · kept' },
  { title: 'Release 1.4 checklist', lines: ['☑ memory fix', '☐ release notes — Maya'], skip: 'same text as the last one' },
  { title: 'Open questions', lines: ['Who owns onboarding?', 'Beta on Intel Macs?'], keep: '00:27:30 · kept' },
];
const slides = SLIDES.map((s, i) => {
  const tex = canvasTex(1024, 640, (g, w, h) => {
    g.fillStyle = s.faces ? '#1d2230' : '#f4f1ea'; g.fillRect(0, 0, w, 576);
    if (s.faces) {
      for (let k = 0; k < 4; k++) {
        const x = 40 + (k % 2) * 482, y = 30 + Math.floor(k / 2) * 272;
        g.fillStyle = ['#3b4a6b', '#4b3b5e', '#2f5a57', '#5e4a3b'][k]; g.fillRect(x, y, 462, 252);
        g.fillStyle = 'rgba(255,255,255,.25)'; g.beginPath(); g.arc(x + 231, y + 110, 58, 0, 7); g.fill(); g.fillRect(x + 150, y + 180, 162, 72);
      }
    } else {
      g.fillStyle = '#1a1d26'; g.font = `400 64px ${SERIF}`; g.fillText(s.title, 64, 120);
      g.fillStyle = '#64d2ff'; g.fillRect(64, 150, 90, 6);
      g.font = `400 36px ${FONT}`; g.fillStyle = '#4a5060';
      (s.lines || []).forEach((l, k) => g.fillText(l, 64, 240 + k * 62));
      if (s.chart) [260, 240, 228, 205, 190, 182].forEach((v, k) => { g.fillStyle = k > 3 ? '#30d158' : '#9aa7bd'; g.fillRect(90 + k * 140, 520 - v * 1.3, 90, v * 1.3); });
      if (s.chart) { g.fillStyle = '#4a5060'; g.font = `400 30px ${FONT}`; g.fillText('240 ms → 182 ms', 640, 120); }
    }
    g.fillStyle = s.keep ? '#30d158' : 'rgba(255,255,255,.08)'; g.fillRect(0, 576, w, 64);
    g.fillStyle = s.keep ? '#04110a' : '#9aa7bd'; g.font = `600 30px ${MONO}`;
    g.fillText(s.keep || `skipped · ${s.skip}`, 28, 618);
  });
  const m = new THREE.Mesh(new THREE.PlaneGeometry(1.5, 0.9375), new THREE.MeshBasicMaterial({ map: tex, transparent: true, depthWrite: false, side: THREE.DoubleSide, color: 0xc4c4c4 }));
  const col = i % 3, row = Math.floor(i / 3); // 3 x 3 grid, right of the text panel
  m.position.set(1.9 + col * 1.75, 1.25 - row * 1.2, -46 - Math.abs(col - 1) * 0.3);
  m.lookAt(0.9, 0.2, -38);
  m.userData = { base: m.position.clone(), keep: !!s.keep, i };
  scene.add(m); return m;
});

// ---------------------------------------------------------------- the note + vault graph
const NOTE_C = V(-1.35, 0, -66);
const noteTex = canvasTex(1024, 1330, (g, w, h) => {
  g.fillStyle = '#1e1e1e'; g.fillRect(0, 0, w, h);
  g.fillStyle = '#262626'; g.fillRect(0, 0, w, 54); g.fillStyle = '#9a9a9a'; g.font = `400 24px ${FONT}`;
  g.fillText('Meetings / Weekly sync.md', 32, 35);
  let y = 104; const L = 56;
  const prop = (k, v, col = '#dcddde') => { g.font = `400 25px ${FONT}`; g.fillStyle = '#8a8a8a'; g.fillText(k, L, y); g.fillStyle = col; g.fillText(v, L + 210, y); y += 40; };
  prop('date', '2026-12-01'); prop('recorded', '10:30'); prop('duration', '32');
  prop('attendees', 'Maya Patel   Alex Chen', '#a88bfa'); prop('speaker_a', 'Maya Patel'); prop('speaker_b', 'Alex Chen'); prop('type', 'meeting');
  g.fillStyle = '#333'; g.fillRect(L, y - 10, w - 2 * L, 2); y += 52;
  g.fillStyle = '#ffffff'; g.font = `700 50px ${FONT}`; g.fillText('Weekly sync', L, y); y += 46;
  g.fillStyle = '#7f7f7f'; g.fillRect(L, y - 24, 4, 34); g.font = `italic 400 23px ${FONT}`;
  g.fillText('Recorded 2026-12-01 · transcribed locally by GhostNotes', L + 18, y); y += 62;
  const h2 = (t) => { g.fillStyle = '#ffffff'; g.font = `600 33px ${FONT}`; g.fillText(t, L, y); y += 46; };
  const li = (t, box) => { g.font = `400 25px ${FONT}`; g.fillStyle = '#dcddde';
    if (box !== undefined) { g.strokeStyle = '#a88bfa'; g.lineWidth = 2; g.strokeRect(L + 4, y - 20, 22, 22); if (box) { g.fillStyle = '#a88bfa'; g.fillRect(L + 4, y - 20, 22, 22); g.fillStyle = '#dcddde'; } g.fillText(t, L + 40, y); }
    else { g.beginPath(); g.arc(L + 12, y - 8, 4, 0, 7); g.fill(); g.fillText(t, L + 30, y); } y += 38; };
  h2('Summary'); li('Maya and Alex agreed the release date and who writes the notes.'); y += 14;
  h2('Decisions'); li('Ship 1.4 on Friday, after the memory fix lands.'); y += 14;
  h2('Action items'); li('Send the release notes (Maya Patel, by Thursday)', false); li('Fix the memory leak (Alex Chen)', true); y += 14;
  h2('Key moments');
  g.fillStyle = '#f4f1ea'; g.fillRect(L, y - 18, 150, 94); g.fillStyle = '#1a1d26'; g.font = `400 18px ${SERIF}`; g.fillText('Q3 roadmap', L + 12, y + 14);
  g.fillStyle = '#dcddde'; g.font = `600 25px ${FONT}`; g.fillText('00:04:12', L + 172, y + 10);
  g.font = `400 23px ${FONT}`; g.fillStyle = '#b5b5b5'; g.fillText('Roadmap slide: 1.4 ships after the memory fix', L + 172, y + 46); y += 122;
  h2('Transcript');
  [['Maya Patel', '00:00:04', "Let's start with the release date..."], ['Me', '00:00:09', 'Friday works if the fix lands.'], ['Alex Chen', '00:00:15', "It'll be in by Wednesday."]]
    .forEach(([n, t, s]) => { g.font = `700 24px ${FONT}`; g.fillStyle = '#ffffff'; g.fillText(n, L, y); const nw = g.measureText(n).width;
      g.font = `400 24px ${FONT}`; g.fillStyle = '#8a8a8a'; g.fillText(` (${t}): `, L + nw, y); const tw = g.measureText(` (${t}): `).width;
      g.fillStyle = '#dcddde'; g.fillText(s, L + nw + tw, y); y += 40; });
});
const note = new THREE.Mesh(new THREE.PlaneGeometry(3.3, 3.3 * 1330 / 1024), new THREE.MeshBasicMaterial({ map: noteTex, transparent: true, depthWrite: false, color: 0xd8d8d8 }));
note.position.copy(NOTE_C); scene.add(note);
const noteGlow = new THREE.Mesh(new THREE.PlaneGeometry(3.42, 3.42 * 1330 / 1024 + 0.12), new THREE.MeshBasicMaterial({ color: 0x7f6df2, transparent: true, depthWrite: false, blending: THREE.AdditiveBlending }));
noteGlow.position.copy(NOTE_C).add(V(0, 0, -0.02)); scene.add(noteGlow);

const graph = new THREE.Group(); scene.add(graph);
const GN = 54, gpos = [];
for (let i = 0; i < GN; i++) {
  const a = Math.random() * Math.PI * 2, r = 2.6 + Math.random() * 3.4;
  gpos.push(V(NOTE_C.x + Math.cos(a) * r * 1.2, NOTE_C.y + (Math.random() - 0.5) * 5, NOTE_C.z - 1.5 - Math.sin(a) * r * 0.7 - Math.random() * 2));
}
const people = [V(NOTE_C.x - 2.3, 2.5, -66.6), V(NOTE_C.x - 2.1, -2.95, -66.3)]; // above and below the page, clear of the panel
gpos.push(...people);
const nodeMesh = new THREE.InstancedMesh(new THREE.SphereGeometry(0.05, 12, 8), new THREE.MeshBasicMaterial({ color: 0xa88bfa, transparent: true }), gpos.length);
gpos.forEach((p, i) => nodeMesh.setMatrixAt(i, new THREE.Matrix4().makeTranslation(p.x, p.y, p.z).scale(V(1, 1, 1).multiplyScalar(i >= GN ? 2.2 : 0.6 + Math.random()))));
graph.add(nodeMesh);
const segs = [];
for (let i = 0; i < GN; i++) for (let j = i + 1; j < GN; j++) if (gpos[i].distanceTo(gpos[j]) < 1.7 && Math.random() < 0.55) segs.push(gpos[i], gpos[j]);
const edges = new THREE.LineSegments(new THREE.BufferGeometry().setFromPoints(segs), new THREE.LineBasicMaterial({ color: 0x5a5f80, transparent: true, depthWrite: false }));
graph.add(edges);
const links = new THREE.LineSegments(new THREE.BufferGeometry().setFromPoints(people.flatMap((p) => [V(NOTE_C.x, 1.2, NOTE_C.z), p])),
  new THREE.LineBasicMaterial({ color: 0xa88bfa, transparent: true, depthWrite: false, blending: THREE.AdditiveBlending }));
graph.add(links);
const peopleTags = [['People/maya-patel', people[0]], ['People/alex-chen', people[1]]].map(([t, p]) => {
  const s = label(t, { color: '#c9b8ff', font: FONT, size: 38, scale: 0.9 }); s.position.copy(p).add(V(0.12, 0.2, 0)); graph.add(s); return s;
});

// ---------------------------------------------------------------- frame loop
const pointer = new THREE.Vector2(), pointerS = new THREE.Vector2();
addEventListener('pointermove', (e) => pointer.set(e.clientX / innerWidth * 2 - 1, -(e.clientY / innerHeight * 2 - 1)), { passive: true });
addEventListener('resize', () => {
  camera.aspect = innerWidth / innerHeight; camera.updateProjectionMatrix();
  renderer.setSize(innerWidth, innerHeight, false); composer.setSize(innerWidth, innerHeight);
});

const near = (p, act, width = 0.7) => THREE.MathUtils.clamp(1 - Math.max(0, Math.abs(p - (act + 0.45)) - 0.45) / (1 - width + 0.15), 0, 1);
const camPos = V(0, 0, 6), camLook = V(0, 0, 0), tmp = V(0, 0, 0);
let t = 0, last = performance.now(), sp = 0, first = true;

function anchorOf(a, pose) { return a.anchor === 'ghost' ? pose.ghost : a.anchor; }

function frame(now) {
  const dt = Math.min(0.05, (now - last) / 1000); last = now;
  if (!motion.paused) t += dt;
  const target = progress();
  sp = first || motion.reduced ? target : sp + (target - sp) * Math.min(1, dt * 5);
  first = false;

  const i = Math.min(Math.floor(sp), ACTS.length - 1), f = sp - i;
  const A = ACTS[i], B = ACTS[Math.min(i + 1, ACTS.length - 1)];
  const pa = actPose(A, A.linear ? Math.min(1, f / 0.85) : 0);
  const pb = actPose(B, 0);
  const m = A.linear ? THREE.MathUtils.clamp((f - 0.85) / 0.15, 0, 1) : hold(f);

  camPos.lerpVectors(pa.cam, pb.cam, m); camLook.lerpVectors(pa.look, pb.look, m);
  pointerS.lerp(pointer, Math.min(1, dt * 3));
  camera.position.copy(camPos).add(tmp.set(pointerS.x * 0.25, pointerS.y * 0.15, 0));
  camera.lookAt(camLook);

  // ghost: travels with the story, bobs, glances at the pointer, dissolves where the story says so
  ghost.position.lerpVectors(pa.ghost, pb.ghost, m);
  ghost.position.y += Math.sin(t * 1.4) * 0.07;
  ghost.scale.setScalar(THREE.MathUtils.lerp(A.gs, B.gs, m));
  ghost.rotation.y = THREE.MathUtils.lerp(ghost.rotation.y, pointerS.x * 0.45, 0.08);
  ghost.rotation.x = THREE.MathUtils.lerp(ghost.rotation.x, -pointerS.y * 0.12, 0.08);
  ghost.rotation.z = Math.sin(t * 0.9) * 0.04;
  const dA = A.pulseDissolve ? Math.sin(Math.min(1, f / 0.8) * Math.PI) * 0.95 : (A.dissolve || 0);
  const dB = B.pulseDissolve ? 0 : (B.dissolve || 0);
  ghostMat.uniforms.uDissolve.value = THREE.MathUtils.lerp(dA, dB, m);
  ghostMat.uniforms.uTime.value = t;
  const blink = (t % 4.2) < 0.12 ? 0.15 : 1;
  eyes.forEach((e) => { e.scale.y = 1.35 * blink; });
  eyeMat.opacity = 1 - Math.min(1, ghostMat.uniforms.uDissolve.value * 1.6);
  phoneMats.forEach((m) => { m.opacity = eyeMat.opacity; });
  phones.visible = eyeMat.opacity > 0.01;

  // particles
  const u = pMat.uniforms;
  u.uTime.value = t; u.uA.value = A.form; u.uB.value = B.form; u.uMix.value = A.form === B.form ? 0 : m;
  u.uCA.value.copy(anchorOf(A, pa)); u.uCB.value.copy(anchorOf(B, pb));
  if (A.form === B.form) u.uCA.value.lerp(u.uCB.value, m);

  // rooms light up as you pass through them
  rings.forEach((r, k) => {
    const d = Math.abs(camera.position.z - ringZ[k]);
    const lit = THREE.MathUtils.clamp(1 - d / 7, 0, 1) * near(sp, 2, 0.55);
    r.ring.material.opacity = 0.15 + lit * 0.85; r.halo.material.opacity = 0.02 + lit * 0.07;
    r.tag.material.opacity = lit; r.g.rotation.z = t * 0.05 * (k % 2 ? 1 : -1);
    r.g.visible = sp > 1.3 && sp < 3.6;
  });

  // voices: names replace labels halfway through the act
  const vNear = near(sp, 3), rename = i === 3 ? THREE.MathUtils.clamp((f - 0.45) / 0.05, 0, 1) : (sp > 3 ? 1 : 0);
  voiceTags.forEach((v) => { v.before.material.opacity = vNear * (v.renamed ? 1 - rename : 1); v.after.material.opacity = v.renamed ? vNear * rename : 0; });

  // slides: each appears in turn; skipped ones fade to a ghost of themselves
  const sNear = near(sp, 4), sf = i === 4 ? f : (sp > 4 ? 1 : 0);
  slides.forEach((s) => {
    const on = THREE.MathUtils.clamp(sf * 12 - s.userData.i, 0, 1);
    const fade = s.userData.keep ? 1 : 1 - 0.8 * THREE.MathUtils.clamp(sf * 12 - s.userData.i - 1, 0, 1);
    s.material.opacity = sNear * on * fade;
    s.position.copy(s.userData.base); s.position.y += Math.sin(t * 0.8 + s.userData.i) * 0.05 + (1 - fade) * 0.4;
    s.visible = sp > 3.2 && sp < 5.6;
  });

  // note and graph
  const nNear = near(sp, 6), nf = i === 6 ? f : (sp > 6 ? 1 : 0);
  note.material.opacity = nNear * THREE.MathUtils.clamp(nf * 3 - 0.2, 0, 1);
  noteGlow.material.opacity = note.material.opacity * 0.18;
  u.uFade.value = 1 - Math.max(note.material.opacity * 0.97, sNear * 0.7); // dust clears so pages stay readable
  const gOn = nNear * THREE.MathUtils.clamp(nf * 2.5 - 0.6, 0, 1);
  nodeMesh.material.opacity = gOn; edges.material.opacity = gOn * 0.6; links.material.opacity = gOn;
  peopleTags.forEach((s) => { s.material.opacity = gOn; });
  graph.rotation.y = 0; note.visible = noteGlow.visible = graph.visible = sp > 5.2 && sp < 8.9;
  const wide = near(sp, 8);
  if (wide > 0) { note.material.opacity = Math.max(note.material.opacity, wide * 0.6); nodeMesh.material.opacity = Math.max(gOn, wide * 0.8); edges.material.opacity = Math.max(edges.material.opacity, wide * 0.5); }

  motes.rotation.z = t * 0.004;
  composer.render();
  requestAnimationFrame(frame);
}
requestAnimationFrame(frame);
