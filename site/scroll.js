// Continuous story position: act i spans progress [i, i+1), measured as the
// viewport centre travels through that section.
const acts = [...document.querySelectorAll('.act')];

export function progress() {
  const mid = innerHeight * 0.5;
  let p = 0;
  for (const el of acts) {
    const r = el.getBoundingClientRect();
    p += Math.min(1, Math.max(0, (mid - r.top) / r.height));
  }
  return Math.min(p, acts.length - 0.001);
}

export const motion = {
  reduced: matchMedia('(prefers-reduced-motion: reduce)').matches,
  paused: false,
};
motion.paused = motion.reduced;
