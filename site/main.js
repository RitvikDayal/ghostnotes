// Draws the decorative waves and runs the small demo controls. The page reads fine without it.
const still = matchMedia('(prefers-reduced-motion: reduce)').matches;

const random = (seed) => () => (seed = (seed * 16807) % 2147483647) / 2147483647;

function bars(el, heights) {
  el.replaceChildren(...heights.map((h) => {
    const i = document.createElement('i');
    i.style.height = h + 'px';
    return i;
  }));
}

// Hero tape: turns of 30 bars alternating between them and you, drawn twice so the scroll loops.
function tape() {
  const rnd = random(29);
  const you = [], them = [];
  for (let i = 0; i < 240; i++) {
    const turn = Math.floor(i / 30) % 2 === 0 ? 'them' : 'you';
    const edge = Math.min(1, (i % 30) / 4, (30 - (i % 30)) / 4);
    const loud = (0.25 + 0.75 * rnd()) * (0.55 + 0.45 * Math.abs(Math.sin(i * 0.7))) * edge;
    const quiet = 0.03 + 0.05 * rnd();
    you.push(Math.max(2, Math.round(116 * (turn === 'you' ? loud : quiet))));
    them.push(Math.max(2, Math.round(116 * (turn === 'them' ? loud : quiet))));
  }
  bars(document.getElementById('tape-you'), you.concat(you));
  bars(document.getElementById('tape-them'), them.concat(them));
}

// The whole 32:14 call, with marks where slides were captured and where you typed a note.
function call() {
  const n = innerWidth < 760 ? 72 : 160;
  const total = 32 * 60 + 14;
  const turns = [[0, .06, 'them'], [.06, .14, 'you'], [.14, .3, 'them'], [.3, .37, 'you'], [.37, .51, 'them'], [.51, .6, 'you'], [.6, .76, 'them'], [.76, .83, 'you'], [.83, 1, 'them']];
  const rnd = random(11);
  const you = [], them = [];
  for (let i = 0; i < n; i++) {
    const t = (i + 0.5) / n;
    const who = turns.find((r) => t >= r[0] && t < r[1])[2];
    const loud = 0.2 + 0.8 * rnd() * (0.6 + 0.4 * Math.abs(Math.sin(i * 0.9 * 160 / n)));
    const quiet = 0.02 + 0.04 * rnd();
    you.push(Math.max(1, Math.round(84 * (who === 'you' ? loud : quiet))));
    them.push(Math.max(1, Math.round(84 * (who === 'them' ? loud : quiet))));
  }
  bars(document.getElementById('wave-you'), you);
  bars(document.getElementById('wave-them'), them);

  const wave = document.getElementById('wave');
  for (const [m, s, label] of [[6, 40, 'slide 06:40'], [12, 2, 'your note 12:02'], [18, 5, 'slide 18:05'], [27, 30, 'slide 27:30']]) {
    const mark = document.createElement('span');
    mark.className = 'mark';
    mark.style.left = (((m * 60 + s) / total) * 100).toFixed(2) + '%';
    const text = document.createElement('span');
    text.className = 'mono';
    text.textContent = label;
    mark.append(text);
    wave.append(mark);
  }
}

// The capsule and the REC label count up from where the example call ends.
function clock() {
  const els = document.querySelectorAll('[data-clock]');
  let sec = 32 * 60 + 14;
  const pad = (v) => String(v).padStart(2, '0');
  setInterval(() => {
    if (document.hidden) return;
    sec += 1;
    const text = pad(Math.floor(sec / 60)) + ':' + pad(sec % 60);
    els.forEach((el) => { el.textContent = text; });
  }, 1000);
}

function capsule() {
  const cap = document.getElementById('cap');
  const btn = document.getElementById('capbtn');
  const hint = document.getElementById('hint');
  btn.addEventListener('click', () => {
    const open = cap.classList.toggle('open');
    btn.setAttribute('aria-expanded', String(open));
    hint.textContent = open ? 'The real capsule opens on hover' : 'Click the capsule';
  });
}

function copy() {
  const btn = document.getElementById('copy');
  const text = 'brew install uv ffmpeg\ngit clone https://github.com/RitvikDayal/ghostnotes.git\ncd ghostnotes && make setup';
  let timer;
  btn.addEventListener('click', async () => {
    try {
      await navigator.clipboard.writeText(text);
      btn.textContent = 'Copied';
    } catch {
      btn.textContent = 'Select to copy';
    }
    clearTimeout(timer);
    timer = setTimeout(() => { btn.textContent = 'Copy'; }, 1800);
  });
}

tape();
call();
capsule();
copy();
if (!still) clock();
