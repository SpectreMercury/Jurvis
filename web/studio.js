// 视频: the video studio (engine/studio.py). Write one prompt, paste many, or tell a story; the jobs queue on the Mac and
// keep going with this page closed. Below: what is being made now, and everything made so far.
import { store, h, fill, get, post, run, notify, sheet, shortTime, ApiError } from './core.js';
import * as ui from './ui.js';
import { icon } from './icons.js';

const MODES = [['single', '单条'], ['batch', '批量'], ['story', '故事']];
const SHAPES = [['wide', '横屏'], ['tall', '竖屏'], ['square', '方形']];
const SECONDS = [[5, '5 秒'], [8, '8 秒'], [10, '10 秒'], [15, '15 秒']];
const QUALITY = [['low', '草稿'], ['mid', '标准'], ['high', '高清']];
const COUNTS = [[0, '自动'], [3, '3 个'], [5, '5 个'], [8, '8 个']];
// Put in front of every prompt. Written in English: the video model follows English best.
const STYLES = [
  ['不加', ''],
  ['真人电影', 'Live-action, cinematic, photorealistic, real people with natural skin texture, shallow depth of field, film lighting.'],
  ['日系动画', '2D Japanese anime style, clean line art, cel shading, vivid colors, hand-drawn animation.'],
  ['3D 动画', 'Stylized 3D animated feature film look, smooth rounded characters, soft global illumination, rich saturated colors.'],
  ['国风水墨', 'Traditional Chinese ink wash painting style animation, flowing brush strokes, rice paper texture, muted colors.'],
  ['复古胶片', 'Vintage 35mm film footage, visible film grain, warm faded colors, 1980s cinema look.'],
  ['赛博朋克', 'Cyberpunk style, neon-lit night city, rain-soaked streets, teal and magenta lighting, cinematic.'],
  ['黏土定格', 'Claymation stop-motion animation, handmade clay characters and sets, visible fingerprints, slightly choppy stop-motion movement.'],
  ['纪录片', 'Documentary footage, handheld camera, natural available light, realistic and unpolished.'],
];
const KIND = { single: '单条', batch: '批量', story: '故事' };
const SHOT = { writing: '写提示词', wait: '等待', run: '生成中', done: '完成', error: '失败' };
const BUSY = ['queued', 'planning', 'rendering', 'joining'];
const FILTERS = [['all', '全部'], ['single', '单条'], ['batch', '批量'], ['story', '故事']];

// ---- choices, remembered on this device ----
const KEY = 'jurvis.studio.';
function recall(name, fallback) {
  try { const v = localStorage.getItem(KEY + name); return v === null ? fallback : JSON.parse(v); } catch { return fallback; }
}
function remember(name, value) {
  try { localStorage.setItem(KEY + name, JSON.stringify(value)); } catch { /* private mode */ }
}
const choice = {
  mode: recall('mode', 'single'), shape: recall('shape', 'wide'), seconds: recall('seconds', 5), quality: recall('quality', 'low'),
  count: recall('count', 0), adult: recall('adult', false), join: recall('join', true), style: recall('style', STYLES[1][1]),
  text: recall('text', { single: '', batch: '', story: '' }),
};
const tooBig = (quality, seconds) => quality === 'high' && seconds === 15;   // runs out of memory on this Mac
if (tooBig(choice.quality, choice.seconds)) choice.seconds = 10;

let data = null;       // last /api/studio
let failure = '';
let timer = null;
let filter = 'all';
let sig = '';
const els = {};
const thumbs = new Map();   // path -> Promise<object URL>

/** Same splitting rule as the engine, so the count shown is the count queued. */
export function splitPrompts(text) {
  text = String(text || '').replace(/\r/g, '').trim();
  if (!text) return [];
  let parts;
  if (/^[ \t]*(-{3,}|={3,})[ \t]*$/m.test(text)) parts = text.split(/^[ \t]*(?:-{3,}|={3,})[ \t]*$/m);
  else if (/^\s*integrated_multimodal_description:/m.test(text)) parts = text.split(/(?=^\s*integrated_multimodal_description:)/m);
  else if (/\n\s*\n/.test(text)) parts = text.split(/\n\s*\n/);
  else parts = text.split('\n');
  return parts.map((p) => p.trim()).filter(Boolean);
}

function seg(items, value, onPick, label) {
  const el = h('div', { class: 'seg', role: 'tablist', 'aria-label': label });
  const buttons = items.map(([v, text]) => h('button', { type: 'button', role: 'tab', dataset: { v: String(v) }, onclick: () => onPick(v) }, text));
  el.append(...buttons);
  el.sync = (current, disabled = () => false) => {
    for (const b of buttons) {
      const v = items.find(([x]) => String(x) === b.dataset.v)[0];
      b.setAttribute('aria-selected', String(v === current));
      b.disabled = disabled(v);
    }
  };
  el.sync(value);
  return el;
}

function field(label, control, hint) {
  return h('div', { class: 'field' }, h('span', null, label), control, hint || null);
}

export function mount(root) {
  els.sub = h('span', { class: 'page-sub' }, '在 Mac 上排队生成，关掉页面也会继续');
  els.mode = seg(MODES, choice.mode, (v) => { choice.mode = v; remember('mode', v); syncForm(); }, '方式');
  els.text = h('textarea', { class: 'input studio-text', rows: 6, 'aria-label': '提示词' });
  els.text.addEventListener('input', () => { choice.text[choice.mode] = els.text.value; remember('text', choice.text); syncCount(); });
  els.count = h('p', { class: 'muted small' });
  els.shots = seg(COUNTS, choice.count, (v) => { choice.count = v; remember('count', v); syncForm(); }, '镜头数');
  els.shotsField = field('镜头数', els.shots);
  els.styles = h('div', { class: 'chips' }, STYLES.map(([name, text]) => h('button', {
    type: 'button', class: 'chip toggle', dataset: { text }, onclick: () => { els.style.value = text; saveStyle(); } }, name)));
  els.style = h('textarea', { class: 'input small-text', rows: 2, placeholder: '不加风格。也可以自己写，会加在每条提示词最前面', 'aria-label': '风格提示词' });
  els.style.value = choice.style;
  els.style.addEventListener('input', saveStyle);
  els.shape = seg(SHAPES, choice.shape, (v) => { choice.shape = v; remember('shape', v); syncForm(); }, '画面');
  els.seconds = seg(SECONDS, choice.seconds, (v) => { choice.seconds = v; remember('seconds', v); syncForm(); }, '时长');
  els.quality = seg(QUALITY, choice.quality, (v) => { choice.quality = v; remember('quality', v); syncForm(); }, '画质');
  els.limit = h('p', { class: 'muted small' }, '高清最长 10 秒：高清 15 秒超出这台 Mac 的内存。');
  els.secondsLabel = h('span', null, '时长');
  els.adult = ui.toggle({ checked: choice.adult, 'aria-label': '成人内容' });
  els.adult.addEventListener('change', () => { choice.adult = els.adult.checked; remember('adult', choice.adult); });
  els.join = ui.toggle({ checked: choice.join, 'aria-label': '拼成一个视频' });
  els.join.addEventListener('change', () => { choice.join = els.join.checked; remember('join', choice.join); });
  els.joinRow = h('div', { class: 'control-row' }, h('span', { class: 'control-label grow' }, '按顺序拼成一个视频', h('span', { class: 'muted small block' }, '每一条也会单独保留')), els.join);
  els.go = h('button', { type: 'button', class: 'btn primary studio-go' });
  els.go.addEventListener('click', () => run(els.go, submit));

  els.now = h('div', { class: 'stack' });
  els.filters = seg(FILTERS, filter, (v) => { filter = v; sig = ''; render(); }, '类型');
  els.library = h('div', { class: 'stack' }, h('p', { class: 'muted' }, '正在读取…'));

  root.append(h('div', { class: 'page studio' },
    h('header', { class: 'page-head' }, h('div', { class: 'page-title' }, h('h1', null, '视频'), els.sub)),
    h('section', { class: 'card studio-form' },
      h('div', { class: 'row spread' }, els.mode),
      els.text, els.count, els.shotsField,
      field('风格', h('div', { class: 'stack studio-style' }, els.styles, els.style)),
      h('div', { class: 'studio-opts' },
        field('画面', els.shape),
        h('div', { class: 'field' }, els.secondsLabel, els.seconds),
        field('画质', els.quality)),
      els.limit,
      h('div', { class: 'stack studio-switches' },
        els.joinRow,
        h('div', { class: 'control-row' }, h('span', { class: 'control-label grow' }, '成人内容', h('span', { class: 'muted small block' }, '加载写实成人 LoRA')), els.adult)),
      h('div', { class: 'row end' }, els.go)),
    els.now,
    h('section', { class: 'stack' },
      h('div', { class: 'row spread' }, h('h2', null, '作品'), els.filters),
      els.library)));
  syncForm();
}

function saveStyle() {
  choice.style = els.style.value.trim();
  remember('style', choice.style);
  for (const b of els.styles.children) b.setAttribute('aria-pressed', String(b.dataset.text === choice.style));
}

function syncCount() {
  if (choice.mode === 'batch') {
    const n = splitPrompts(els.text.value).length;
    els.count.textContent = n ? `识别到 ${n} 条。条数不对的话，在每条之间单独放一行 ---` : '一次贴入很多条：每条之间空一行，或者单独放一行 ---';
  } else if (choice.mode === 'story') {
    els.count.textContent = '本机 Qwen 会把故事分成几个镜头，逐个生成，最后拼成一个视频。';
  } else {
    els.count.textContent = '';
  }
  els.count.hidden = !els.count.textContent;
}

function syncForm() {
  const mode = choice.mode;
  els.mode.sync(mode);
  els.text.value = choice.text[mode] || '';
  els.text.rows = mode === 'single' ? 4 : 8;
  els.text.placeholder = mode === 'single' ? '想要什么画面？例如：雨夜的东京街头，一个女孩撑着红伞走过霓虹灯下'
    : mode === 'batch' ? '把很多条提示词一次贴进来，会一条接一条排队生成'
      : '写下你的故事，人物、发生了什么、说了什么话';
  els.shotsField.hidden = mode !== 'story';
  els.shots.sync(choice.count);
  els.joinRow.hidden = mode !== 'batch';
  els.secondsLabel.textContent = mode === 'story' ? '每个镜头的时长' : mode === 'batch' ? '每条的时长' : '时长';
  els.shape.sync(choice.shape);
  els.seconds.sync(choice.seconds, (v) => tooBig(choice.quality, v));
  els.quality.sync(choice.quality, (v) => tooBig(v, choice.seconds));
  els.limit.hidden = !(choice.quality === 'high' || choice.seconds === 15);
  els.go.textContent = mode === 'story' ? '开始制作' : mode === 'batch' ? '全部加入排队' : '开始生成';
  saveStyle();
  syncCount();
}

async function submit() {
  const text = els.text.value.trim();
  if (!text) { els.text.focus(); throw new ApiError(choice.mode === 'story' ? '请先写下你的故事' : choice.mode === 'batch' ? '请先贴入提示词' : '请先写一段画面描述', 400); }
  const busy = data && data.job && BUSY.includes(data.job.state);
  if (!data || !data.running) els.sub.textContent = '正在启动视频工坊，大约半分钟…';
  await post('/api/studio/jobs', {
    mode: choice.mode, text, style: choice.style, shape: choice.shape, seconds: choice.seconds, quality: choice.quality,
    adult: choice.adult, join: choice.join, count: choice.count,
  });
  notify(busy ? '已加入排队' : '已开始，做好后会出现在下面', 'info');
  await load();
}

// ---- loading ----
async function load() {
  try {
    data = await get('/api/studio');
    failure = '';
  } catch (err) {
    if (err instanceof ApiError && err.status === 401) return;
    failure = err.message;
  }
  render();
  schedule();
}
function schedule() {
  clearTimeout(timer);
  if (store.tab !== 'studio' || document.visibilityState === 'hidden') return;
  const busy = data && data.job && BUSY.includes(data.job.state);
  timer = setTimeout(load, busy ? 3000 : 15000);
}
document.addEventListener('visibilitychange', () => { if (store.tab === 'studio' && document.visibilityState === 'visible') load(); });

export function activate() { sig = ''; load(); }
export function reset() { data = null; failure = ''; sig = ''; clearTimeout(timer); }

// ---- rendering ----
function render() {
  if (!els.now) return;
  const next = JSON.stringify([data, failure, filter]);
  if (next === sig) return;
  sig = next;
  const job = data && data.job;
  const working = job && BUSY.includes(job.state);
  const queued = (data && data.queue) || [];
  els.sub.textContent = !data ? '在 Mac 上排队生成，关掉页面也会继续'
    : !data.running ? '视频工坊没有运行，提交时会自动启动'
      : working ? (queued.length ? `正在生成 · 后面还有 ${queued.length} 个任务` : '正在生成') : '空闲，可以开始新的视频';
  fill(els.now, failure ? h('div', { class: 'note error' }, failure) : null, working || queued.length ? nowCard(job, queued) : (job ? lastNote(job) : null));
  renderLibrary();
}

function nowCard(job, queued) {
  const shots = job.shots || [];
  const done = shots.filter((s) => s.state === 'done' || s.state === 'error').length;
  const share = shots.length ? done / shots.length : 0;
  const stop = h('button', { type: 'button', class: 'btn small danger' }, '停止');
  stop.addEventListener('click', () => run(stop, async () => {
    const more = queued.length ? `，排队中的 ${queued.length} 个任务也会一起取消` : '';
    if (!await ui.ask(`停止正在生成的视频${more}？已经做好的会保留。`, { ok: '停止', danger: true })) return;
    const result = await post('/api/studio/stop');
    notify(result.cancelled ? `已停止，取消了 ${result.cancelled} 个排队任务` : '已停止', 'info');
    await load();
  }));
  const title = job.kind === 'story' ? '分镜' : job.kind === 'batch' ? '这一批' : '这一条';
  return h('section', { class: 'card studio-now' },
    h('div', { class: 'row spread' },
      h('div', { class: 'row grow' }, h('span', { class: 'live' }, KIND[job.kind] || '任务'), h('strong', { class: 'clip' }, label(job))),
      stop),
    h('p', { class: 'muted' }, job.phase || ''),
    shots.length ? h('div', { class: 'studio-bar', role: 'progressbar', 'aria-valuemin': 0, 'aria-valuemax': shots.length, 'aria-valuenow': done },
      h('span', { style: `width:${Math.max(4, share * 100)}%` })) : null,
    shots.length > 1 || job.kind === 'story' ? h('div', { class: 'stack' }, h('h3', null, title + `（${done} / ${shots.length}）`),
      h('ol', { class: 'studio-shots' }, shots.map((s, i) => h('li', { class: 'studio-shot', dataset: { state: s.state } },
        h('span', { class: 'studio-n' }, String(i + 1)),
        h('span', { class: 'grow' }, h('span', { class: 'block clip' }, s.title || `第 ${i + 1} 条`),
          s.summary && s.summary !== s.title ? h('span', { class: 'muted small block clip' }, s.summary) : null,
          s.state === 'error' && s.error ? h('span', { class: 'error-text small block' }, s.error) : null),
        h('span', { class: 'badge' + (s.state === 'done' ? ' ok' : '') }, SHOT[s.state] || s.state))))) : null,
    queued.length ? h('div', { class: 'stack' }, h('h3', null, `排队中（${queued.length}）`),
      h('ul', { class: 'plain-list' }, queued.map((q) => h('li', { class: 'row' }, h('span', { class: 'badge' }, KIND[q.kind] || ''),
        h('span', { class: 'clip grow' }, q.label || ''), q.count ? h('span', { class: 'muted small' }, q.kind === 'story' ? `${q.count} 个镜头` : `${q.count} 条`) : null)))) : null);
}

function lastNote(job) {
  if (!job.finished || Date.now() / 1000 - job.finished > 1800) return null;   // only a recent outcome is news
  const bad = job.state === 'error';
  return h('div', { class: 'note' + (bad ? ' error' : '') }, (bad ? '上一个任务没有完成：' : job.state === 'stopped' ? '' : '上一个任务：') + (job.phase || ''));
}

/** The words the user wrote: the style sentence put in front of every prompt says nothing about this one video. */
function plain(text) {
  let t = String(text || '').trim();
  for (const [, style] of STYLES) if (style && t.startsWith(style)) t = t.slice(style.length).trim();
  return t.replace(/^integrated_multimodal_description:\s*(\[Shot 1\]\s*)?/, '').replace(/\s+/g, ' ');
}

function label(job) {
  const text = job.story || (job.shots && job.shots[0] ? job.shots[0].summary : '');
  return String(text || '').replace(/\s+/g, ' ').slice(0, 60);
}

function thumb(path) {
  if (!thumbs.has(path)) {
    const p = get('/api/studio/thumbnail?size=320&path=' + encodeURIComponent(path), { blob: true }).then((b) => URL.createObjectURL(b));
    p.catch(() => thumbs.delete(path));
    thumbs.set(path, p);
  }
  return thumbs.get(path);
}

function card(group) {
  const cover = group.film || group.clips[0];
  const box = h('span', { class: 'lib-thumb studio-thumb' }, icon('video', 20));
  thumb(cover.path).then((url) => fill(box, h('img', { src: url, alt: '', loading: 'lazy' }))).catch(() => {});
  const count = group.clips.length;
  const note = group.kind === 'single' ? '' : group.film ? `${count} 段 · 已拼接` : `${count} 段`;
  const button = h('button', { class: 'lib-card', type: 'button', onclick: () => open(group) }, box,
    h('span', { class: 'studio-meta' },
      h('span', { class: 'row' }, h('span', { class: 'badge' }, KIND[group.kind]), note ? h('span', { class: 'muted small' }, note) : null,
        h('span', { class: 'muted small studio-time' }, shortTime(group.time))),
      h('span', { class: 'studio-caption' }, plain(group.text) || (group.clips[0] && plain(group.clips[0].title + ' ' + group.clips[0].text)) || '没有记录提示词')));
  return button;
}

function renderLibrary() {
  const videos = ((data && data.videos) || []).filter((g) => filter === 'all' || g.kind === filter);
  els.filters.sync(filter);
  if (!data) return;
  if (!videos.length) {
    fill(els.library, h('div', { class: 'empty studio-empty' }, h('span', { class: 'tile round' }, icon('video')),
      h('p', { class: 'empty-title' }, filter === 'all' ? '还没有视频' : '这一类还没有视频'),
      h('p', { class: 'muted' }, '在上面写一段画面描述，做好的视频会出现在这里。')));
    return;
  }
  fill(els.library, h('div', { class: 'lib-grid studio-grid' }, videos.slice(0, 120).map(card)));
}

// ---- watching ----
// Away from home (any address but the home network) a lighter copy plays first; 原画 switches to the original.
const AWAY = !/^(localhost|127\.|10\.|192\.168\.|172\.(1[6-9]|2\d|3[01])\.)/.test(location.hostname) && !location.hostname.endsWith('.local');

/** A signed link the <video> element opens itself, so it streams in ranges and starts at once. */
async function videoLink(path, small) {
  const result = await get('/api/studio/link?small=' + (small ? 'true' : 'false') + '&path=' + encodeURIComponent(path));
  return location.origin + result.url;
}

function player(item, name) {
  const box = h('div', { class: 'studio-player' });
  const show = async (small) => {
    fill(box, h('p', { class: 'muted small' }, small ? '正在准备适合在外面看的版本…' : '正在载入视频…'));
    try {
      const [url, original] = await Promise.all([videoLink(item.path, small), small ? videoLink(item.path, false) : null]);
      const full = h('button', { type: 'button', class: 'btn small' }, '看原画');
      full.addEventListener('click', () => show(false));
      fill(box, h('video', { class: 'lightbox', src: url, controls: true, playsInline: true, preload: 'metadata' }),
        h('div', { class: 'row end' }, small ? h('span', { class: 'muted small grow' }, '在外面先看压缩版') : null, small ? full : null,
          h('a', { class: 'btn small', href: original || url, download: name || item.path.split('/').pop() }, '保存到这台设备')));
    } catch (err) { fill(box, h('p', { class: 'error-text' }, '视频读取失败：' + err.message)); }
  };
  show(AWAY);
  box.release = () => { for (const v of box.querySelectorAll('video')) { v.pause(); v.removeAttribute('src'); v.load(); } };
  return box;
}

function open(group) {
  const players = [];
  const watch = (item, name) => { const p = player(item, name); players.push(p); return p; };
  const main = group.film || group.clips[0];
  const body = h('div', { class: 'stack studio-sheet' }, watch(main, `${KIND[group.kind]}-${group.id}.mp4`),
    group.text ? h('p', { class: 'studio-prompt' }, group.text) : null);
  if (group.clips.length > (group.film ? 0 : 1)) {
    const list = h('div', { class: 'stack' });
    for (const c of group.clips) {
      if (!group.film && c === main) continue;
      const slot = h('div', { class: 'stack' });
      const show = h('button', { type: 'button', class: 'btn small' }, icon('video', 15), '播放');
      show.addEventListener('click', () => { show.remove(); slot.append(watch(c)); });
      list.append(h('article', { class: 'card studio-clip' },
        h('div', { class: 'row spread' }, h('strong', { class: 'clip grow' }, c.title), show),
        c.text ? h('p', { class: 'muted small memory-content' }, c.text) : null, slot));
    }
    body.append(h('h3', null, group.film ? `分段（${group.clips.length}）` : `其余分段（${group.clips.length - 1}）`), list);
  }
  const close = sheet(`${KIND[group.kind]} · ${shortTime(group.time)}`, body, { wide: true });
  // The sheet removes itself; free the videos' memory once it is gone.
  const watcher = new MutationObserver(() => {
    if (!body.isConnected) { watcher.disconnect(); for (const p of players) p.release(); }
  });
  watcher.observe(document.body, { childList: true });
  return close;
}
