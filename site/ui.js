import { progress, motion } from './scroll.js';

// ---- capsule: the app's Island modes, replayed as a page toy ----
const cap = document.getElementById('capsule');
const timeEl = document.getElementById('cap-time');
const stageEl = document.getElementById('cap-stage');
const nameIn = document.getElementById('cap-name');
const doneName = document.getElementById('cap-done-name');
const bars = [...cap.querySelectorAll('.cap-row .bars i')];
const STAGES = ['split', 'asr', 'diarize', 'merge', 'summarize', 'format']; // worker stage names
let started = 0, idleSince = performance.now(), pinned = false, timers = [];

function setMode(mode, expand = false) {
  cap.dataset.mode = mode;
  pinned = expand;
  sizeCapsule(expand);
}
function sizeCapsule(expand) {
  const body = cap.querySelector(`.cap-body .m-${cap.dataset.mode === 'silence' ? 'recording' : cap.dataset.mode}`);
  cap.classList.toggle('expanded', !!expand && !!body);
  if (expand && body) cap.style.setProperty('--exp-h', 34 + body.scrollHeight + 'px');
}
cap.addEventListener('mouseenter', () => { if (cap.dataset.mode !== 'hidden') sizeCapsule(true); });
cap.addEventListener('mouseleave', () => { if (!pinned) sizeCapsule(false); });

function record() { started = performance.now(); setMode('recording'); }
function stop() { setMode('naming', true); nameIn.focus({ preventScroll: true }); timers.push(setTimeout(save, 5 * 60 * 1000)); }
function save() {
  timers.forEach(clearTimeout); timers = [];
  doneName.textContent = nameIn.value || 'Untitled meeting';
  setMode('processing');
  STAGES.forEach((s, i) => timers.push(setTimeout(() => { stageEl.textContent = `${s} · ${i + 1} of 6`; }, i * 650)));
  timers.push(setTimeout(() => { setMode('done', true); timers.push(setTimeout(() => { pinned = false; sizeCapsule(false); }, 3500)); }, STAGES.length * 650));
}
function later() { timers.forEach(clearTimeout); timers = []; setMode('hidden'); }

cap.addEventListener('click', (e) => {
  const act = e.target.closest('button')?.dataset.act;
  if (!act) return;
  ({ record, stop, save, later, dismiss: () => setMode('hidden'),
     'jump-note': () => document.getElementById('vault').scrollIntoView({ behavior: motion.reduced ? 'auto' : 'smooth' }) }[act])();
});
nameIn.addEventListener('keydown', (e) => { if (e.key === 'Enter') save(); });

// ⌃⌥R, the app's hotkey (Ctrl+Alt+R here, since you may not be on a Mac)
addEventListener('keydown', (e) => {
  if (e.ctrlKey && e.altKey && e.code === 'KeyR') {
    e.preventDefault();
    const m = cap.dataset.mode;
    if (m === 'recording' || m === 'silence') stop(); else if (m !== 'naming' && m !== 'processing') record();
  }
});
['scroll', 'pointermove', 'keydown'].forEach((t) => addEventListener(t, () => { idleSince = performance.now(); }, { passive: true }));

setTimeout(() => { if (cap.dataset.mode === 'suggest') setMode('suggest', true); }, 1400);
// unlike the app, a web page shouldn't hold a prompt over its content: fold it after a while
setTimeout(() => { if (cap.dataset.mode === 'suggest') { pinned = false; sizeCapsule(false); } }, 9000);

function tickCapsule(now) {
  const m = cap.dataset.mode;
  if (m === 'recording' || m === 'silence') {
    const s = Math.floor((now - started) / 1000);
    timeEl.textContent = `${String(Math.floor(s / 60)).padStart(2, '0')}:${String(s % 60).padStart(2, '0')}`;
    // the page goes "silent" when you stop interacting, like the app's two-sided silence check
    const silent = now - idleSince > 20000;
    if (silent !== (m === 'silence')) cap.dataset.mode = silent ? 'silence' : 'recording';
    const t = now / 1000;
    const them = silent ? 0 : Math.max(0, Math.sin(t * 0.7) * 0.5 + 0.5) * (0.55 + 0.45 * Math.abs(Math.sin(t * 11.3) * Math.sin(t * 4.1)));
    const you = silent ? 0 : Math.max(0, -Math.sin(t * 0.7) * 0.5 + 0.2) * (0.6 + 0.4 * Math.abs(Math.sin(t * 9.7)));
    [them * 0.7, them, you, you * 0.7].forEach((l, i) => { bars[i].style.height = 3 + 13 * Math.min(1, l) + 'px'; });
  }
}

// ---- rail, rooms list, share wipe ----
const rail = [...document.querySelectorAll('.rail a')];
const rooms = [...document.querySelectorAll('.rooms li')];
function tickPage() {
  const p = progress();
  const act = Math.floor(p);
  rail.forEach((a) => a.classList.toggle('on', +a.dataset.i === act));
  const roomP = act === 2 ? (p - 2) : act > 2 ? 1 : 0;
  rooms.forEach((li, i) => li.classList.toggle('lit', roomP * 7 - 0.5 > i));
}

const shareDemo = document.getElementById('share-demo');
const slider = document.getElementById('share-slider');
const setWipe = (v) => shareDemo.style.setProperty('--wipe', v + '%');
slider.addEventListener('input', () => setWipe(slider.value));
setWipe(slider.value);

const toggle = document.getElementById('motion-toggle');
const syncToggle = () => { toggle.textContent = motion.paused ? 'Play motion' : 'Pause motion'; toggle.setAttribute('aria-pressed', motion.paused); };
toggle.addEventListener('click', () => { motion.paused = !motion.paused; syncToggle(); });
syncToggle();

function loop(now) { tickCapsule(now); tickPage(); requestAnimationFrame(loop); }
requestAnimationFrame(loop);
