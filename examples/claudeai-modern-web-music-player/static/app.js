'use strict';

/* ================================================================== */
/* state + helpers                                                     */
/* ================================================================== */
const $ = (s) => document.querySelector(s);
const audio = $('#audio');
const STORE_KEY = 'soundtrack.playlists.v1';   // liked tracks + user playlists
const SOURCES_KEY = 'soundtrack.sources.v1';   // which music sources are switched on
const MAX_PAGE = 50;                           // mirrors the server-side cap
const TOUCH = window.matchMedia('(hover: none)').matches;

const tracks = new Map();   // key -> {key, token, id, source, song_name, singers, album, ext, file_size, duration, cover_url, ...}
let queue = [];             // ordered keys of what plays next
let queueCtx = null;        // {kind: 'search'|'liked'|'playlist'|'free', id} — where the queue was adopted from
let detachedIdx = null;     // index the current track had before it was removed from the queue
let currentKey = null;
let playSeq = 0;            // guards against out-of-order async play() calls
const retried = new Set();  // tracks whose audio stream was re-resolved once (tokens expire with the server)
let rowEls = new Map();     // key -> <li> currently rendered
let selectedKey = null;
let view = { type: 'search', id: null };
const scrollPos = {};
let search = null, searchSeq = 0;
let collectKey = null;          // track the collect popover is open for
let pendingCollectKey = null;   // track to add to a playlist created from that popover
let importJob = null;
let ioSupported = 'IntersectionObserver' in window;

const esc = (s) => String(s || '').replace(/[&<>"]/g, c => ({ '&': '&amp;', '<': '&lt;', '>': '&gt;', '"': '&quot;' }[c]));
/* a track is identified by source + the source's own id, so it dedupes across pages and survives restarts */
const keyOf = (p) => p.source + '|' + (p.id || (p.song_name + '|' + p.singers));
const recKey = (r) => keyOf({ source: r.source, id: r.id, song_name: r.song_name, singers: r.singers });
/* a file of the local library (see /api/library): its id is its path inside the music folder, the album
   it belongs to the folder above. It plays straight from the disk, so it needs no token and never expires. */
const LOCAL_MIME = { mp3: 'audio/mpeg', flac: 'audio/flac', wav: 'audio/wav', m4a: 'audio/mp4', aac: 'audio/aac',
                     ogg: 'audio/ogg', opus: 'audio/ogg', ape: 'audio/x-ape', wma: 'audio/x-ms-wma' };
function localTrack(p) {
  const id = p.id || '';
  const albumId = p.album_id !== undefined ? p.album_id : (id.includes('/') ? id.slice(0, id.lastIndexOf('/')) : '');
  return {
    key: keyOf(p), token: '', id, source: 'local', source_label: '本地',
    song_name: p.song_name || '', singers: p.singers || '', album: p.album || '', ext: (p.ext || '').toLowerCase(),
    file_size: p.file_size || '', duration: p.duration || '',
    // (a final answer says with cover: false that the album has no cover at all: show the placeholder at once)
    cover_url: p.cover === false ? '' : `/api/library/cover?id=${encodeURIComponent(albumId)}`,
    has_lyric: !!p.lyric, lossless: ['flac', 'wav', 'ape'].includes(String(p.ext || '').toLowerCase()),
    local: true, url: `/api/library/play?id=${encodeURIComponent(id)}`,
  };
}
function toTrack(p) {
  if (p.source === 'local') return localTrack(p);
  return {
    key: keyOf(p), token: p.token || '', id: p.id || '', source: p.source || '', source_label: p.source_label || '',
    song_name: p.song_name || '', singers: p.singers || '', album: p.album || '', ext: p.ext || '',
    file_size: p.file_size || '', duration: p.duration || '', cover_url: p.cover_url || '',
    has_lyric: !!p.has_lyric, lossless: !!p.lossless,
  };
}
/* what gets persisted: only what is needed to find the track again (download URLs expire, ids don't) */
const recOf = (t) => ({ id: t.id, source: t.source, song_name: t.song_name, singers: t.singers, album: t.album,
                        ext: t.ext, file_size: t.file_size, duration: t.duration, cover: t.cover_url });
function ensureTrack(rec) {   // hydrate a saved record, reusing a live token when we have one
  const key = recKey(rec);
  let t = tracks.get(key);
  if (!t) { t = toTrack({ ...rec, cover_url: rec.cover }); tracks.set(key, t); }
  return t;
}
/* whether the browser's own decoder can play a library file (Monkey's Audio and WMA, for example, it cannot) */
const localPlayable = (t) => !t || !t.local || !!audio.canPlayType(LOCAL_MIME[t.ext] || '');
/* covers go through the server (some hosts block hotlinking / need a referer); a library album's cover is
   served by the server too */
const coverSrc = (t) => t.local ? t.cover_url
  : !t.cover_url ? ''
  : t.token ? `/api/cover/${t.token}`
  : `/api/cover?url=${encodeURIComponent(t.cover_url)}`;
/* The cover CDNs now and then refuse a URL they served a minute earlier (Kuwo's does so for 20-40 s at a
   time, refusing ~3 of every 4 requests), so a failed image is retried several times over the next ~40 s
   before it is given up on. Each retry is a short request: long-hanging ones would occupy the browser's
   few connections per host and hold up search, lyrics and audio. Until an attempt succeeds the ♪ placeholder
   (the image's next sibling, when there is one) stays on top. coverLoad/coverError are inline handlers, so
   they have to be global. */
const COVER_RETRY_MS = [1200, 4000, 10000, 25000];
const coverImg = (src, attrs = '') => `<img src="${esc(src)}" ${attrs}onload="coverLoad(this)" onerror="coverError(this)">`;
const coverPlaceholder = (img) => { const el = img.nextElementSibling; return el && el.classList.contains('ph') ? el : { style: {} }; };
function coverLoad(img) {
  delete img.dataset.retry; delete img.dataset.base;
  coverPlaceholder(img).style.display = 'none';
}
function coverError(img) {
  const attempt = Number(img.dataset.retry || 0);
  if (attempt < COVER_RETRY_MS.length) {
    img.dataset.retry = attempt + 1;
    img.dataset.base ||= img.src;   // a retry only appends a cache-busting suffix to the original URL
    setTimeout(() => { img.src = `${img.dataset.base}${img.dataset.base.includes('?') ? '&' : '?'}retry=${attempt + 1}`; }, COVER_RETRY_MS[attempt]);
  }
  coverPlaceholder(img).style.display = 'grid';
}

const ICON_PLAY = `<svg viewBox="0 0 24 24" width="15" height="15"><path d="M8 5v14l11-7z" fill="currentColor"/></svg>`;
const ICON_DL = `<svg viewBox="0 0 24 24" width="15" height="15"><path d="M12 3v10m0 0l-4-4m4 4l4-4M5 19h14" fill="none" stroke="currentColor" stroke-width="2" stroke-linecap="round" stroke-linejoin="round"/></svg>`;
const ICON_PLUS = `<svg viewBox="0 0 24 24" width="15" height="15"><path d="M12 5v14M5 12h14" fill="none" stroke="currentColor" stroke-width="2" stroke-linecap="round"/></svg>`;
const ICON_HEART = `<svg viewBox="0 0 24 24" width="15" height="15"><path d="M12 20.4l-1.35-1.23C5.4 14.36 2 11.28 2 7.5 2 4.42 4.42 2 7.5 2c1.74 0 3.41.81 4.5 2.09C13.09 2.81 14.76 2 16.5 2 19.58 2 22 4.42 22 7.5c0 3.78-3.4 6.86-8.65 11.68L12 20.4z" fill="none" stroke="currentColor" stroke-width="1.8" stroke-linejoin="round"/></svg>`;
const ICON_X = `<svg viewBox="0 0 24 24" width="14" height="14"><path d="M6 6l12 12M18 6L6 18" fill="none" stroke="currentColor" stroke-width="2" stroke-linecap="round"/></svg>`;
const ICON_LIST = `<svg viewBox="0 0 24 24" width="16" height="16"><path d="M9 18V6l10-2v11" fill="none" stroke="currentColor" stroke-width="1.8" stroke-linecap="round" stroke-linejoin="round"/><circle cx="6.8" cy="18" r="2.6" fill="none" stroke="currentColor" stroke-width="1.8"/><circle cx="16.8" cy="15" r="2.6" fill="none" stroke="currentColor" stroke-width="1.8"/></svg>`;
const ICON_PEN = `<svg viewBox="0 0 24 24" width="12" height="12"><path d="M12 20h9" fill="none" stroke="currentColor" stroke-width="2" stroke-linecap="round"/><path d="M16.5 3.5a2.1 2.1 0 013 3L7 19l-4 1 1-4z" fill="none" stroke="currentColor" stroke-width="2" stroke-linecap="round" stroke-linejoin="round"/></svg>`;

/* quality badge: SQ for lossless, HQ when size/duration implies a high-bitrate lossy file.
   musicdl doesn't always expose a bitrate, so it is estimated from file size and duration. */
function estKbps(t) {
  const parts = String(t.duration || '').trim().split(':').map(Number);
  if (!parts.length || parts.some(isNaN)) return 0;
  const secs = parts.reduce((acc, v) => acc * 60 + v, 0);
  const m = String(t.file_size || '').match(/([\d.]+)\s*(KB|MB|GB)?/i);
  if (!m || !secs) return 0;
  const bytes = parseFloat(m[1]) * ({ KB: 1024, MB: 1024 ** 2, GB: 1024 ** 3 }[(m[2] || '').toUpperCase()] || 1);
  return Math.round(bytes * 8 / secs / 1000);
}
function qualityTag(t) {
  if (t.lossless) return '<span class="q-tag sq">SQ</span>';
  if (estKbps(t) >= 256) return '<span class="q-tag hq">HQ</span>';
  return '';
}
/* musicdl returns "hh:mm:ss"; show "mm:ss" unless the track is an hour or longer */
function fmtDur(d) {
  const p = String(d || '').trim().split(':');
  if (p.length === 3 && p[0] === '00') return p.slice(1).join(':');
  return String(d || '').trim() || '—';
}

/* ================================================================== */
/* playlists store (liked + user lists), persisted in localStorage     */
/* ================================================================== */
function loadStore() {
  try {
    const s = JSON.parse(localStorage.getItem(STORE_KEY) || 'null');
    if (s && Array.isArray(s.liked) && Array.isArray(s.lists)
        && s.lists.every(l => l && typeof l.name === 'string' && Array.isArray(l.tracks))) return s;
  } catch (e) { /* fall through to an empty store */ }
  return { liked: [], lists: [] };
}
let store = loadStore();
function saveStore() { try { localStorage.setItem(STORE_KEY, JSON.stringify(store)); } catch (e) { /* quota */ } }
const isLiked = (key) => store.liked.some(r => recKey(r) === key);
const plHas = (pl, key) => pl.tracks.some(r => recKey(r) === key);

function pruneTracks() {   // search results pile up; keep only what is still referenced
  const keep = new Set(queue);
  if (currentKey) keep.add(currentKey);
  store.liked.forEach(r => keep.add(recKey(r)));
  store.lists.forEach(l => l.tracks.forEach(r => keep.add(recKey(r))));
  if (library) library.albums.forEach(a => a.tracks.forEach(p => keep.add(keyOf(p))));   // the library's rows are drawn from `tracks` too
  [...tracks.keys()].forEach(k => { if (!keep.has(k)) tracks.delete(k); });
}

function toggleLike(key) {
  const t = tracks.get(key);
  if (!t) return;
  const i = store.liked.findIndex(r => recKey(r) === key);
  if (i >= 0) { store.liked.splice(i, 1); toast(`已从我喜欢移除《${t.song_name}》`); }
  else { store.liked.push(recOf(t)); toast(`已添加到我喜欢《${t.song_name}》`); }
  saveStore(); refreshLikeUI();
  if (view.type === 'liked') renderCurrentView();
}

function toggleInPlaylist(pl, key, addOnly) {
  const t = tracks.get(key);
  if (!t) return;
  const i = pl.tracks.findIndex(r => recKey(r) === key);
  if (i >= 0 && addOnly) return;
  if (i >= 0) { pl.tracks.splice(i, 1); toast(`已从「${pl.name}」移除`); }
  else { pl.tracks.push(recOf(t)); toast(`已收藏到「${pl.name}」`); }
  saveStore(); renderPlaylistNav();
  if (view.type === 'playlist' && view.id === pl.id) renderCurrentView();
}

function refreshLikeUI() {
  $('#likedCount').textContent = store.liked.length;
  const liked = currentKey ? isLiked(currentKey) : false;
  $('#npLikeBtn').classList.toggle('liked', liked);
  $('#npLikeBtn').title = liked ? '取消喜欢' : '喜欢';
  rowEls.forEach((li, key) => {
    const on = isLiked(key), btn = li.querySelector('.a-like');
    li.classList.toggle('is-liked', on);
    btn.classList.toggle('liked', on);
    btn.title = on ? '取消喜欢' : '喜欢';
  });
}

/* ================================================================== */
/* views: search / liked / playlist / album share one list;            */
/* the library is a grid of albums that becomes a list when filtered   */
/* ================================================================== */
const viewId = () => view.type + (view.id ? ':' + view.id : '');
const isNarrow = () => window.matchMedia('(max-width: 900px)').matches;
const isLibraryGrid = () => view.type === 'library' && !libFilterText();

function currentViewKeys() {
  if (view.type === 'search') return search ? search.items : [];
  if (view.type === 'liked') return store.liked.map(recKey);
  if (view.type === 'library') return libraryFilterKeys();
  if (view.type === 'album') { const a = libraryAlbum(view.id); return a ? a.tracks.map(keyOf) : []; }
  const pl = store.lists.find(x => x.id === view.id);
  return pl ? pl.tracks.map(recKey) : [];
}

function showView(type, id = null) {
  scrollPos[viewId()] = $('#resultsWrap').scrollTop;
  view = { type, id };
  document.body.classList.toggle('view-list', type === 'liked' || type === 'playlist');
  $('#sourcebar').hidden = type !== 'search';
  document.body.classList.remove('nav-open');
  if (type === 'library' || type === 'album') ensureLibrary();
  renderNavState(); renderPlaylistNav(); renderCurrentView();
  $('#resultsWrap').scrollTop = scrollPos[viewId()] || 0;
  maybeLoadMore();   // coming back to a short result list: fill the view straight away
}

function renderNavState() {
  const navView = view.type === 'album' ? 'library' : view.type;   // an album is inside the library
  document.querySelectorAll('.nav-item[data-view]').forEach(el => {
    const own = el.dataset.view === navView && navView !== 'playlist';
    el.classList.toggle('active', own || (el.dataset.view === 'playlist' && view.type === 'playlist' && el.dataset.id === view.id));
  });
}

function setPlaceholder(kind) {
  const ph = $('#placeholder');
  ph.hidden = false;
  const copy = {
    home: ['从一句歌词开始', '输入关键词，结果会随搜索逐条浮现，滚动到底部会自动加载下一页。'],
    none: ['没有找到结果', '换个关键词，或在上方启用更多音乐源。'],
    liked: ['还没有喜欢的歌曲', '搜索到喜欢的歌，点 ♥ 就会出现在这里。'],
    playlist: ['歌单还是空的', '在搜索结果里点 ＋ 收藏到这个歌单，或用「导入歌单链接」整单搬过来。'],
    libraryLoading: ['正在读取本地音乐…', '正在扫描音乐文件夹，歌手和时长会在几秒内补齐。'],
    libraryEmpty: ['音乐文件夹里还没有歌', '用 musicdl 或这个播放器下载的歌曲会出现在这里。也可以把自己的歌按「歌手 / 专辑」放进音乐文件夹，再点「刷新」。'],
    libraryNone: ['没有匹配的歌曲', '换个关键词，或清空筛选看全部专辑。'],
    libraryError: ['读取本地音乐失败', '服务器没有响应，稍后点「刷新」重试。'],
  }[kind];
  $('#placeholderTitle').textContent = copy[0];
  $('#placeholderDesc').textContent = copy[1];
  $('#hotSearch').hidden = kind !== 'home';
  $('#phAction').hidden = kind !== 'liked' && kind !== 'playlist';
}

function renderCurrentView() {
  const list = $('#results'), keys = currentViewKeys();
  list.innerHTML = ''; rowEls = new Map();
  const isSearch = view.type === 'search', isGrid = isLibraryGrid();
  $('#resultsHead').hidden = isSearch ? !search : !keys.length;   // column headers for list views too
  $('#viewHead').hidden = isSearch || view.type === 'library';
  $('#libHead').hidden = view.type !== 'library';
  $('#libGrid').hidden = !isGrid;
  $('#loadMore').hidden = !isSearch || !search;
  if (isSearch) {
    if (!search) setPlaceholder('home');
    else if (!search.items.length && search.done) setPlaceholder('none');
    else $('#placeholder').hidden = true;
  } else if (view.type === 'library') {
    renderLibraryHead();
    if (isGrid) renderLibraryGrid();
    const state = libraryState();
    if (state === 'loading') setPlaceholder('libraryLoading');
    else if (state === 'error') setPlaceholder('libraryError');
    else if (!library.albums.length) setPlaceholder('libraryEmpty');
    else if (!isGrid && !keys.length) setPlaceholder('libraryNone');
    else $('#placeholder').hidden = true;
  } else {
    if (!keys.length) setPlaceholder(view.type === 'liked' ? 'liked' : 'playlist');
    else $('#placeholder').hidden = true;
    renderViewHead(keys);
  }
  keys.forEach(k => { const li = renderRow(k, true); if (li) list.appendChild(li); });
  updatePlayingRows(); updateLoadMoreUI();
}

function renderViewHead(keys) {
  $('#viewHead').hidden = false;
  $('#vhBack').hidden = true;
  const cov = $('#vhCover');
  cov.className = 'vh-cover';
  if (view.type === 'album') {
    const a = libraryAlbum(view.id);
    if (!a) { showView('library'); return; }   // the folder is gone
    const exts = [...new Set(a.tracks.map(p => (p.ext || '').toUpperCase()))].join(' / ');
    $('#vhBadge').textContent = a.kind ? `本地${a.kind}` : a.id ? '本地专辑' : '本地歌曲';
    $('#vhTitle').textContent = a.title;
    $('#vhSub').textContent = [a.artist, a.year, `共 ${keys.length} 首`, exts].filter(Boolean).join(' · ');
    $('#vhRename').hidden = true; $('#vhDelete').hidden = true;
    $('#vhBack').hidden = false;
    cov.innerHTML = a.cover ? coverImg(coverSrc(tracks.get(keys[0])), 'alt="" ') : '<span class="vh-cover-fallback">♪</span>';
    return;
  }
  const liked = view.type === 'liked';
  const pl = liked ? null : store.lists.find(x => x.id === view.id);
  if (!liked && !pl) { showView('search'); return; }   // the playlist was deleted meanwhile
  $('#vhBadge').textContent = liked ? '我的音乐' : '歌单';
  $('#vhTitle').textContent = liked ? '我喜欢' : pl.name;
  $('#vhSub').textContent = `共 ${keys.length} 首歌曲`;
  $('#vhRename').hidden = liked; $('#vhDelete').hidden = liked;
  cov.className = 'vh-cover' + (liked ? ' liked-hero' : '');
  const covers = keys.map(k => tracks.get(k)).filter(t => t && coverSrc(t)).slice(0, 4);
  if (!covers.length) cov.innerHTML = `<span class="vh-cover-fallback">${liked ? '♥' : '♪'}</span>`;
  else if (covers.length < 4) cov.innerHTML = coverImg(coverSrc(covers[0]), 'alt="" ');
  else { cov.classList.add('mosaic'); cov.innerHTML = covers.slice(0, 4).map(t => coverImg(coverSrc(t), 'alt="" ')).join(''); }
}

/* one list row; every row for a key is rebuilt on each render, so rowEls is authoritative */
function renderRow(key, noAnim) {
  const t = tracks.get(key);
  if (!t) return null;
  const removable = view.type === 'liked' || view.type === 'playlist';
  const playable = localPlayable(t);
  const li = document.createElement('li');
  li.className = 'row' + (isLiked(key) ? ' is-liked' : '') + (noAnim ? ' no-anim' : '') + (playable ? '' : ' unplayable');
  li.dataset.key = key;
  const src = coverSrc(t);
  const cover = src
    ? `${coverImg(src, 'loading="lazy" ')}<span class="ph" style="display:none">♪</span>`
    : `<span class="ph">♪</span>`;
  const acts = [
    `<button type="button" class="a-play" title="${playable ? '播放' : `浏览器不支持 ${esc(t.ext.toUpperCase())} 格式`}">${ICON_PLAY}</button>`,
    `<button type="button" class="a-like${isLiked(key) ? ' liked' : ''}" title="${isLiked(key) ? '取消喜欢' : '喜欢'}">${ICON_HEART}</button>`,
    `<button type="button" class="a-col" title="收藏到歌单">${ICON_PLUS}</button>`,
  ];
  if (!t.local) acts.push(`<button type="button" class="a-dl" title="下载">${ICON_DL}</button>`);   // a library file is downloaded already
  if (removable) acts.push(`<button type="button" class="a-rm" title="移除">${ICON_X}</button>`);
  li.innerHTML = `
    <div class="r-cover" title="播放">
      ${cover}
      <span class="cv-play">${ICON_PLAY}</span>
      <span class="eq"><i></i><i></i><i></i></span>
    </div>
    <div class="r-title">
      <div class="name-line"><span class="name">${esc(t.song_name)}</span><span class="liked-mark">♥</span></div>
      <div class="artist">${esc(t.singers)}</div>
    </div>
    <div class="r-album">${esc(t.album) || '—'}</div>
    <div class="r-dur">${esc(fmtDur(t.duration))}</div>
    <div class="r-size ${t.lossless ? 'lossless' : ''}">${qualityTag(t)}${esc(t.file_size) || '—'}</div>
    <div class="r-src"><span class="tag${t.local ? ' local' : ''}">${esc(t.local ? '本地' : t.source)}</span></div>
    <div class="r-act">${acts.join('')}</div>`;
  li.querySelector('.a-play').onclick = (e) => { e.stopPropagation(); playInView(key); };
  li.querySelector('.a-like').onclick = (e) => { e.stopPropagation(); toggleLike(key); };
  li.querySelector('.a-col').onclick = (e) => { e.stopPropagation(); openCollect(key, e.currentTarget); };
  const dl = li.querySelector('.a-dl');
  if (dl) dl.onclick = (e) => { e.stopPropagation(); startDownload(key, e.currentTarget); };
  const rm = li.querySelector('.a-rm');
  if (rm) rm.onclick = (e) => { e.stopPropagation(); removeFromView(key); };
  li.querySelector('.r-cover').onclick = (e) => {
    e.stopPropagation();
    if (currentKey === key) togglePlay(); else playInView(key);
  };
  li.onclick = () => { if (TOUCH) playInView(key); else selectRow(key); };
  li.ondblclick = () => { if (!TOUCH) playInView(key); };
  rowEls.set(key, li);
  return li;
}

function selectRow(key) {
  selectedKey = key;
  rowEls.forEach((li, k) => li.classList.toggle('selected', k === key));
}
function moveSelection(dir) {
  const keys = currentViewKeys();
  if (!keys.length) return;
  let i = keys.indexOf(selectedKey);
  i = i === -1 ? (dir > 0 ? 0 : keys.length - 1) : Math.min(keys.length - 1, Math.max(0, i + dir));
  selectRow(keys[i]);
  const li = rowEls.get(keys[i]);
  if (li) li.scrollIntoView({ block: 'nearest' });
}

function updatePlayingRows() {
  rowEls.forEach((li, key) => {
    li.classList.toggle('playing', key === currentKey);
    li.classList.toggle('paused', key === currentKey && audio.paused);
  });
}

function removeFromView(key) {
  const t = tracks.get(key);
  if (view.type === 'liked') { toggleLike(key); return; }
  const pl = store.lists.find(x => x.id === view.id);
  if (!pl || !t) return;
  toggleInPlaylist(pl, key);
}

/* ================================================================== */
/* local library: the audio files in the music folder on the server    */
/* (one folder = one album; /api/library lists them)                   */
/* ================================================================== */
let library = null;            // {root, complete, albums, sig, at} as /api/library last answered
let librarySeq = 0, libraryTimer = 0;
const LIBRARY_REFRESH_MS = 2 * 60 * 1000;   // look for new files again after this long
const libraryState = () => !library ? 'loading' : library.error ? 'error' : 'ready';
const libraryAlbum = (id) => library ? library.albums.find(a => a.id === id) : null;
const libraryTracks = () => library ? library.albums.flatMap(a => a.tracks) : [];
const libFilterText = () => $('#libFilter').value.trim().toLowerCase();
/* what the display depends on. The first answer comes before the server has read every file's tags
   (singer, duration, embedded covers), later ones are complete: that change must be drawn too. */
const librarySig = (d) => JSON.stringify([d.complete, d.root,
  d.albums.map(a => [a.id, a.title, a.kind, a.year, a.artist, a.cover, a.tracks.map(p => [p.song_name, p.singers, p.duration, p.lyric])])]);

async function ensureLibrary(force, poll) {
  if (!force && library && !library.error && Date.now() - library.at < LIBRARY_REFRESH_MS) return library;
  const seq = ++librarySeq;
  clearTimeout(libraryTimer);
  if (!poll) $('#libRefresh').classList.add('busy');
  let data;
  try {
    const res = await fetch('/api/library', { cache: 'no-store' });
    if (!res.ok) throw new Error(res.status);
    data = await res.json();
  } catch (err) {
    if (seq !== librarySeq) return library;
    if (!poll) $('#libRefresh').classList.remove('busy');
    if (!library) library = { root: '', complete: true, albums: [], sig: '', at: 0, error: true };
    if (view.type === 'library' || view.type === 'album') renderCurrentView();
    return library;
  }
  if (seq !== librarySeq) return library;
  if (!poll) $('#libRefresh').classList.remove('busy');
  const sig = librarySig(data), redraw = !library || library.sig !== sig;
  library = { ...data, sig, at: Date.now() };
  if (redraw) {   // every library track is drawn (and queued, liked...) through `tracks`
    library.albums.forEach(a => a.tracks.forEach(p => tracks.set(keyOf(p), toTrack(p))));
    renderLibraryNav();
    if (view.type === 'library' || view.type === 'album') renderCurrentView();
  }
  /* the server answers before it has read every file's tags (singer, duration, embedded covers) and keeps
     reading them in the background: ask again until an answer is complete */
  if (!data.complete) libraryTimer = setTimeout(() => ensureLibrary(true, true), 1500);
  return library;
}

function renderLibraryNav() {
  $('#libCount').textContent = library && !library.error ? libraryTracks().length : '';
}

function renderLibraryHead() {
  const state = libraryState(), q = libFilterText();
  const albums = library ? library.albums.length : 0, n = libraryTracks().length;
  $('#libSub').textContent = state === 'loading' ? '正在扫描音乐文件夹…'
    : state === 'error' ? '读取失败'
    : q ? `找到 ${libraryFilterKeys().length} 首`
    : `${albums} 张专辑 · ${n} 首` + (library.complete ? '' : ' · 正在读取歌手和时长…');
  const path = $('#libPath');
  $('#libPathText').textContent = library && library.root ? library.root.split('/').filter(Boolean).pop() : '';
  path.title = library ? `音乐文件夹：${library.root}` + (library.downloads ? `\n播放器下载的歌：${library.downloads}` : '') : '';
  path.hidden = !(library && library.root);
  $('#libPlayAll').disabled = $('#libShuffle').disabled = !n;
}

function renderLibraryGrid() {
  const grid = $('#libGrid');
  grid.innerHTML = '';
  const frag = document.createDocumentFragment();
  library.albums.forEach(a => {
    const card = document.createElement('button');
    card.type = 'button'; card.className = 'lib-card'; card.dataset.id = a.id;
    const cover = `/api/library/cover?id=${encodeURIComponent(a.id)}`;
    card.innerHTML =
      `<div class="lib-cover">${a.cover ? coverImg(cover, 'loading="lazy" ') + '<span class="ph" style="display:none">♪</span>' : '<span class="ph">♪</span>'}` +
        (a.kind ? `<span class="lib-badge">${esc(a.kind)}</span>` : '') +
        `<span class="lib-play" title="播放这张专辑">${ICON_PLAY}</span></div>` +
      `<div class="lib-name" title="${esc(a.title)}">${esc(a.title)}</div>` +
      `<div class="lib-meta">${esc([a.artist, a.year, `${a.tracks.length} 首`].filter(Boolean).join(' · '))}</div>`;
    card.onclick = () => showView('album', a.id);
    card.querySelector('.lib-play').onclick = (e) => { e.stopPropagation(); playLibraryAlbum(a.id); };
    frag.appendChild(card);
  });
  grid.appendChild(frag);
}

/* the library rows that match the filter box (song, singer or album) */
function libraryFilterKeys() {
  const q = libFilterText(), out = [];
  if (!q || !library) return out;
  library.albums.forEach(a => a.tracks.forEach(p => {
    if ((p.song_name + ' ' + p.singers + ' ' + p.album).toLowerCase().includes(q)) out.push(keyOf(p));
  }));
  return out;
}

/* a set of library tracks as the queue, playing the first (a format the browser cannot decode is skipped) */
function playLibrary(keys, shuffle) {
  keys = keys.filter(k => tracks.has(k) && localPlayable(tracks.get(k)));
  if (!keys.length) { toast('没有可以播放的歌曲'); return; }
  if (shuffle) for (let i = keys.length - 1; i > 0; i--) {   // Fisher-Yates
    const j = Math.floor(Math.random() * (i + 1));
    [keys[i], keys[j]] = [keys[j], keys[i]];
  }
  queue = keys; queueCtx = { kind: 'library', id: null }; detachedIdx = null;
  scheduleQueueRender();
  play(keys[0]);
}
const playLibraryAlbum = (id) => playLibrary((libraryAlbum(id) || { tracks: [] }).tracks.map(keyOf));

/* ================================================================== */
/* sidebar playlists                                                   */
/* ================================================================== */
function renderPlaylistNav() {
  const wrap = $('#playlistNav');
  wrap.innerHTML = '';
  $('#likedCount').textContent = store.liked.length;
  if (!store.lists.length) {
    wrap.innerHTML = '<div class="pl-empty">还没有歌单，点右上角的 ＋ 新建一个</div>';
    return;
  }
  store.lists.forEach(pl => {
    const el = document.createElement('div');
    el.className = 'nav-item pl-item' + (view.type === 'playlist' && view.id === pl.id ? ' active' : '');
    el.dataset.view = 'playlist'; el.dataset.id = pl.id;
    el.setAttribute('role', 'button'); el.tabIndex = 0;
    el.innerHTML = `${ICON_LIST}<span class="nav-title">${esc(pl.name)}</span><span class="nav-count">${pl.tracks.length}</span>` +
      `<span class="pl-acts"><button type="button" class="pl-ren" title="重命名">${ICON_PEN}</button><button type="button" class="pl-del" title="删除歌单">${ICON_X}</button></span>`;
    el.onclick = () => showView('playlist', pl.id);
    el.onkeydown = (e) => { if (e.key === 'Enter' || e.key === ' ') { e.preventDefault(); showView('playlist', pl.id); } };
    el.querySelector('.pl-ren').onclick = (e) => { e.stopPropagation(); openPlaylistModal('rename', pl); };
    el.querySelector('.pl-del').onclick = (e) => { e.stopPropagation(); confirmDeletePlaylist(pl); };
    wrap.appendChild(el);
  });
}

let modalMode = 'create', renameId = null;
function openPlaylistModal(mode, pl) {
  modalMode = mode; renameId = pl ? pl.id : null;
  $('#playlistModalTitle').textContent = mode === 'create' ? '新建歌单' : '重命名歌单';
  $('#playlistModalSubmit').textContent = mode === 'create' ? '创建' : '保存';
  const input = $('#playlistNameInput');
  input.value = pl ? pl.name : '';
  openModal('playlistModal');
  input.focus(); input.select();
}
function submitPlaylistModal(e) {
  e.preventDefault();
  const name = $('#playlistNameInput').value.trim();
  if (!name) { toast('请输入歌单名称'); return; }
  if (modalMode === 'create') {
    const pl = { id: 'p' + Date.now().toString(36) + Math.random().toString(36).slice(2, 5), name, tracks: [] };
    store.lists.push(pl);
    if (pendingCollectKey) { toggleInPlaylist(pl, pendingCollectKey, true); pendingCollectKey = null; }
    saveStore(); toast(`已创建歌单「${name}」`);
    closeModal('playlistModal');
    showView('playlist', pl.id);
  } else {
    const pl = store.lists.find(x => x.id === renameId);
    if (pl) { pl.name = name; saveStore(); toast('已重命名'); renderPlaylistNav(); if (view.type === 'playlist' && view.id === pl.id) renderCurrentView(); }
    closeModal('playlistModal');
  }
}
function confirmDeletePlaylist(pl) {
  askConfirm('删除歌单', `确定删除歌单「${pl.name}」吗？里面的 ${pl.tracks.length} 首歌只是从歌单移除，不会影响我喜欢。`, '删除', () => {
    store.lists = store.lists.filter(x => x.id !== pl.id);
    saveStore();
    if (queueCtx && queueCtx.kind === 'playlist' && queueCtx.id === pl.id) queueCtx = { kind: 'free' };
    if (view.type === 'playlist' && view.id === pl.id) showView('search'); else renderPlaylistNav();
    toast(`已删除歌单「${pl.name}」`);
  });
}

/* ================================================================== */
/* collect popover (add the track to 我喜欢 / a playlist / new one)    */
/* ================================================================== */
function closeCollect() {
  if (collectKey === null) return;
  collectKey = null;
  $('#collectMenu').hidden = true;
}
function openCollect(key, anchor) {
  if (collectKey === key) { closeCollect(); return; }
  closeCollect();
  if (!tracks.has(key)) return;
  const menu = $('#collectMenu');
  const parts = [`<div class="cm-title">收藏到</div>`,
    `<button type="button" class="cm-item${isLiked(key) ? ' in' : ''}" data-target="liked">${ICON_HEART}<span>我喜欢</span><span class="cm-count">${store.liked.length}</span></button>`];
  store.lists.forEach(pl => parts.push(
    `<button type="button" class="cm-item${plHas(pl, key) ? ' in' : ''}" data-target="${pl.id}" title="${esc(pl.name)}">${ICON_LIST}<span>${esc(pl.name)}</span><span class="cm-count">${pl.tracks.length}</span></button>`));
  parts.push(`<button type="button" class="cm-item create" data-target="create">${ICON_PLUS}<span>新建歌单</span></button>`);
  menu.innerHTML = parts.join('');
  menu.hidden = false; menu.style.visibility = 'hidden';
  const r = anchor.getBoundingClientRect();
  let left = Math.max(8, Math.min(r.right - menu.offsetWidth, window.innerWidth - menu.offsetWidth - 8));
  let top = r.bottom + 6;
  if (top + menu.offsetHeight > window.innerHeight - 88 - 8) top = r.top - menu.offsetHeight - 6;   // flip up when low on space
  top = Math.max(8, Math.min(top, window.innerHeight - 88 - 8 - menu.offsetHeight));                // always inside the viewport
  menu.style.left = left + 'px'; menu.style.top = top + 'px'; menu.style.visibility = '';
  collectKey = key;
  menu.onclick = (e) => {
    const btn = e.target.closest('.cm-item');
    if (!btn) return;
    const target = btn.dataset.target;
    if (target === 'liked') toggleLike(key);
    else if (target === 'create') { pendingCollectKey = key; openPlaylistModal('create'); }
    else { const pl = store.lists.find(x => x.id === target); if (pl) toggleInPlaylist(pl, key); }
    closeCollect();
  };
}
document.addEventListener('mousedown', (e) => {
  if (collectKey !== null && !e.target.closest('#collectMenu') && !e.target.closest('.a-col')) closeCollect();
});
document.addEventListener('keydown', (e) => { if (e.key === 'Escape') { closeCollect(); document.body.classList.remove('nav-open'); } });

/* ================================================================== */
/* modals                                                              */
/* ================================================================== */
function openModal(id) { closeCollect(); document.getElementById(id).hidden = false; }
function closeModal(id) { document.getElementById(id).hidden = true; }
document.querySelectorAll('[data-close]').forEach(b => { b.onclick = () => closeModal(b.dataset.close); });
document.querySelectorAll('.modal-backdrop').forEach(bd => {
  bd.addEventListener('mousedown', (e) => { if (e.target === bd) closeModal(bd.id); });
});
function anyModalOpen() { return [...document.querySelectorAll('.modal-backdrop')].some(m => !m.hidden); }
function askConfirm(title, message, okLabel, onOk) {
  $('#confirmTitle').textContent = title;
  $('#confirmMessage').textContent = message;
  const ok = $('#confirmOkBtn');
  ok.textContent = okLabel;
  ok.onclick = () => { closeModal('confirmModal'); onOk(); };
  openModal('confirmModal');
  ok.focus();
}

/* ================================================================== */
/* playlist link import: background job on the server, polled here     */
/* ================================================================== */
function setImportBusy(on) {
  ['#importPlaylistBtn', '#importCtaBtn'].forEach(s => $(s).classList.toggle('busy', on));
  $('#importCtaBtn').querySelector('span').textContent = on ? '正在导入歌单…' : '导入歌单链接';
}
function resetImportUI() {
  $('#importErr').hidden = true; $('#importDone').hidden = true;
  $('#importProg').hidden = true;
  $('#importBarFill').style.width = '0%';
  $('#importStatText').textContent = '准备解析…';
  $('#importStatCount').textContent = '';
}
function showImportError(msg) {
  $('#importErr').textContent = msg; $('#importErr').hidden = false;
  $('#importProg').hidden = true;
  $('#importSubmitBtn').disabled = false;
}
function updateImportProgress(s) {
  const total = s.total || 0, done = s.done || 0;
  $('#importProg').hidden = false;
  const bar = $('#importBarFill').parentElement;
  if (!total) {
    bar.classList.add('indeterminate');
    $('#importStatText').textContent = '正在获取歌单信息…';
    $('#importStatCount').textContent = '';
    return;
  }
  bar.classList.remove('indeterminate');
  $('#importBarFill').style.width = Math.min(100, done / total * 100) + '%';
  $('#importStatText').textContent = `正在解析 ${done} / ${total}`;
  const elapsed = (Date.now() - importJob.started) / 1000;
  const remain = done > 0 ? Math.round(elapsed / done * (total - done)) : 0;
  $('#importStatCount').textContent = remain > 0 ? `预计还需约 ${remain >= 60 ? Math.ceil(remain / 60) + ' 分钟' : remain + ' 秒'}` : '';
}
function openImportModal() {
  resetImportUI();
  $('#importSubmitBtn').disabled = !!importJob;
  if (importJob) { $('#importUrlInput').value = importJob.url; updateImportProgress(importJob.last || {}); }
  openModal('importModal');
  const input = $('#importUrlInput');
  input.focus();
  if (!importJob) input.select();
}
async function startImport(e) {
  e.preventDefault();
  if (importJob) { toast('已有导入任务在进行中'); return; }
  const input = $('#importUrlInput');
  const url = input.value.trim();
  if (!url) { input.focus(); return; }
  resetImportUI();
  $('#importProg').hidden = false;
  $('#importBarFill').parentElement.classList.add('indeterminate');
  $('#importStatText').textContent = '正在提交…';
  try {
    const res = await fetch('/api/playlist/import', {
      method: 'POST', headers: { 'Content-Type': 'application/json' }, body: JSON.stringify({ url }),
    }).then(r => r.json());
    if (res.error) { showImportError(res.error); return; }
    importJob = { id: res.job_id, url, started: Date.now(), last: {}, timer: 0 };
    setImportBusy(true);
    pollImport();
  } catch (err) {
    showImportError('无法连接服务器，请稍后重试');
  }
}
function pollImport() {
  const job = importJob;
  if (!job) return;
  if (Date.now() - job.started > 60 * 60 * 1000) {   // give up polling after an hour; the server keeps going
    importJob = null; setImportBusy(false);
    showImportError('导入用时过长，已停止等待。歌单过大时可以稍后再试，或拆成几个小歌单导入。');
    return;
  }
  fetch(`/api/playlist/import/${job.id}`)
    .then(r => r.json())
    .then(s => {
      if (importJob !== job) return;
      if (s.status === 'running') { job.last = s; updateImportProgress(s); job.timer = setTimeout(pollImport, 1000); }
      else if (s.status === 'done') { importJob = null; setImportBusy(false); finishImport(s); }
      else { importJob = null; setImportBusy(false); showImportError(s.message || '导入失败'); }
    })
    .catch(() => { if (importJob === job) job.timer = setTimeout(pollImport, 2000); });
}
function finishImport(s) {
  const seen = new Set(), recs = [];
  (s.tracks || []).forEach(p => {
    const t = toTrack(p);
    if (seen.has(t.key)) return;
    seen.add(t.key);
    if (!tracks.has(t.key)) tracks.set(t.key, t);
    recs.push(recOf(t));
  });
  const pl = { id: 'p' + Date.now().toString(36) + Math.random().toString(36).slice(2, 5),
               name: (s.name || '').trim() || `${s.source_label || ''}导入的歌单`, tracks: recs };
  store.lists.push(pl); saveStore();
  renderPlaylistNav();
  const modalOpen = !$('#importModal').hidden;
  if (modalOpen) {
    $('#importProg').hidden = true;
    const done = $('#importDone');
    done.textContent = `已导入 ${recs.length} 首到歌单「${pl.name}」`;
    done.hidden = false;
    $('#importSubmitBtn').disabled = false;
    showView('playlist', pl.id);
    setTimeout(() => { closeModal('importModal'); $('#importUrlInput').value = ''; }, 1600);
  } else {
    toast(`歌单「${pl.name}」导入完成，共 ${recs.length} 首`);
  }
}

/* ================================================================== */
/* sources / chips                                                     */
/* ================================================================== */
let sources = [];
function activeSources() { return [...document.querySelectorAll('.chip.on')].map(c => c.dataset.id); }
function persistSources() { try { localStorage.setItem(SOURCES_KEY, JSON.stringify(activeSources())); } catch (e) { /* ignore */ } }
function updateChipAll() {
  const all = sources.length > 0 && activeSources().length === sources.length;
  $('#selectAllSources').classList.toggle('on', all);
  $('#selectAllSources').textContent = all ? '取消全选' : '全选';
}
async function loadSources() {
  sources = await fetch('/api/sources').then(r => r.json());
  let saved = null;
  try { saved = JSON.parse(localStorage.getItem(SOURCES_KEY) || 'null'); } catch (e) { /* ignore */ }
  const chosen = Array.isArray(saved) && saved.length ? new Set(saved) : null;
  const wrap = $('#chips');
  wrap.innerHTML = '';
  sources.forEach(src => {
    const chip = document.createElement('button');
    chip.type = 'button';
    chip.className = 'chip' + ((chosen ? chosen.has(src.id) : src.default) ? ' on' : '');
    chip.dataset.id = src.id;
    chip.innerHTML = `<span class="dot"></span>${esc(src.label)}`;
    chip.onclick = () => {
      chip.classList.toggle('on');
      if (!activeSources().length) chip.classList.add('on');   // at least one source must stay on
      persistSources(); updateChipAll();
      if ($('#searchInput').value.trim()) runSearch();           // re-query so the change is visible at once
    };
    wrap.appendChild(chip);
  });
  updateChipAll();
}
$('#selectAllSources').onclick = () => {
  const chips = [...document.querySelectorAll('.chip')];
  const all = chips.every(c => c.classList.contains('on'));
  chips.forEach((c, i) => c.classList.toggle('on', !all || i === 0));   // "取消全选" keeps the first source
  persistSources(); updateChipAll();
  if ($('#searchInput').value.trim()) runSearch();
};

/* ================================================================== */
/* search: streamed page by page, next page loads near the end         */
/* ================================================================== */
$('#searchForm').addEventListener('submit', (e) => { e.preventDefault(); runSearch(); });

const PAGE_WATCHDOG_MS = 60000;   // the fast part of a page never taking this long = stalled
const PAGE_RETRIES = 2;           // stalled pages are requested again this many times before giving up
const SLOW_SOURCE_STRIKES = 2;    // a source timing out with nothing this many pages in a row is dropped for this search

function closeStreams(s) { for (const es of s.streams) es.close(); s.streams.clear(); }

function runSearch() {
  const q = $('#searchInput').value.trim();
  if (!q) { toast('先输入想听的歌名或歌手'); $('#searchInput').focus(); return; }
  if (search) closeStreams(search);
  pruneTracks();
  if (currentKey === null) { queue = []; queueCtx = null; detachedIdx = null; scheduleQueueRender(); }   // nothing playing yet: the queue follows the search
  search = { id: ++searchSeq, q, sources: activeSources(), page: 0, items: [], done: false, loading: false,
             keys: new Set(), streams: new Set(), exhausted: new Set(), timedOut: new Set(), strikes: new Map(), answered: false, stalls: 0,
             since: 0, watchdogs: new Map() };
  selectedKey = null;
  if (view.type !== 'search') showView('search'); else renderCurrentView();
  $('#resultsWrap').scrollTop = 0;
  setStatus(true, '搜索中…');
  loadPage();
}

function loadPage() {
  const s = search;
  if (!s || s.loading || s.done) return;
  const live = s.sources.filter(x => !s.exhausted.has(x));
  if (!live.length || s.page >= MAX_PAGE) { s.done = true; updateLoadMoreUI(); setStatus(false, statusText()); return; }
  s.page++; s.loading = true; s.since = Date.now();
  const page = s.page;
  let added = 0, ready = false;
  setStatus(true, page === 1 ? '搜索中…' : `正在加载第 ${page} 页…`);
  updateLoadMoreUI();
  const es = new EventSource(`/api/search?q=${encodeURIComponent(s.q)}&sources=${live.join(',')}&page=${page}`);
  s.streams.add(es);
  // `failed`: the connection died; `ended`: the server closed it after `done`
  const finish = (failed, ended) => finishPage(s, es, page, live, () => added, () => ready, failed, ended);
  es.addEventListener('result', (ev) => {
    if (search !== s) return;
    let t;
    try { t = toTrack(JSON.parse(ev.data)); } catch (err) { return; }
    // already loaded on an earlier page of this search (`tracks` also holds liked / queued / playing
    // tracks of earlier searches, which must show up again)
    if (s.keys.has(t.key)) return;
    s.keys.add(t.key);
    tracks.set(t.key, t); s.items.push(t.key); added++;
    if (!queueCtx && currentKey === null) queueCtx = { kind: 'search', id: s.id };
    if (queueCtx && queueCtx.kind === 'search' && queueCtx.id === s.id) { queue.push(t.key); appendQueueItem(t.key); }
    $('#resultsHead').hidden = false;
    $('#placeholder').hidden = true;
    if (view.type === 'search') { const li = renderRow(t.key, false); if (li) $('#results').appendChild(li); }
    setStatus(true, `已找到 ${s.items.length} 首…`);
    if (s.loading) updateLoadMoreUI();                  // keep the count at the bottom moving too
  });
  es.addEventListener('source_done', (ev) => {
    if (search !== s) return;
    const d = JSON.parse(ev.data);
    s.answered = true;
    if (d.count) { s.strikes.delete(d.source); return; }
    if (!d.timed_out) { s.exhausted.add(d.source); return; }   // a source with nothing more is not asked again
    s.timedOut.add(d.source);                                // ... while one that merely timed out is asked again,
    const strikes = (s.strikes.get(d.source) || 0) + 1;       // unless it keeps timing out with nothing
    s.strikes.set(d.source, strikes);
    if (strikes >= SLOW_SOURCE_STRIKES) s.exhausted.add(d.source);
  });
  es.addEventListener('source_error', (ev) => {
    if (search !== s) return;
    try { s.exhausted.add(JSON.parse(ev.data).source); } catch (err) { /* ignore */ }
  });
  es.addEventListener('page_ready', () => { if (search === s) { ready = true; pageReady(s, page, () => added); } });
  es.addEventListener('done', () => finish(false, true));
  es.onerror = () => finish(true, false);
  // The server hands every page over within seconds. If that never happens the request was never
  // sent or hung (seen inside embedded browsers): forget the stream and ask for the page again.
  const fire = () => { if (search === s && s.loading && s.page === page) finish(true, false); };
  s.watchdogs.set(page, { timer: setTimeout(fire, PAGE_WATCHDOG_MS), fire });
}

// the fast part of the newest page is in: stop spinning; scrolling may now ask for the next page
// while the slow sources of this one keep streaming
function pageReady(s, page, added) {
  if (search !== s || !s.loading || s.page !== page) return;
  s.loading = false;
  setStatus(false, statusText());
  updateLoadMoreUI();
  if (added()) maybeLoadMore();    // nothing new so far: let the stragglers decide whether the search is over
}

function finishPage(s, es, page, live, added, ready, failed, ended) {
  if (search !== s || !s.streams.delete(es)) return;   // already finished: the `error` that follows `done`, or a watchdog that fired late
  es.close();
  const wd = s.watchdogs.get(page);
  if (wd) { clearTimeout(wd.timer); s.watchdogs.delete(page); }
  if (s.page !== page) return;                         // an earlier page ending late: its tracks were appended as they arrived
  if (!ready()) pageReady(s, page, added);
  if (added()) { s.stalls = 0; maybeLoadMore(); return; }
  // nothing new on this page: either the sources are exhausted, or something went wrong (the
  // stream died, or a source that is not known to be empty never answered)
  const stalled = !ended || live.some(x => !s.exhausted.has(x));
  if (stalled && s.stalls < PAGE_RETRIES) { s.stalls++; s.page--; toast('网络有点不稳定，正在重试…'); loadPage(); return; }
  s.done = true;
  if (stalled) toast(page === 1 ? '搜索连接中断，请检查网络后重试' : '加载中断了，请稍后重新搜索');
  setStatus(false, statusText());
  if (page === 1 && !s.items.length) renderCurrentView();
  updateLoadMoreUI();
}

// timers are throttled in a hidden tab: look for a stalled page as soon as the user is back
document.addEventListener('visibilitychange', () => {
  const s = search;
  if (document.visibilityState !== 'visible' || !s || !s.loading || Date.now() - s.since < PAGE_WATCHDOG_MS) return;
  const wd = s.watchdogs.get(s.page);
  if (wd) wd.fire();
});

function maybeLoadMore() {
  const s = search;
  if (!s || s.loading || s.done || view.type !== 'search' || !s.items.length) return;
  const wrap = $('#resultsWrap').getBoundingClientRect(), sen = $('#loadSentinel').getBoundingClientRect();
  if (sen.top < wrap.bottom + 240) loadPage();           // the sentinel is (nearly) in view
}
if (ioSupported) {
  new IntersectionObserver((entries) => { if (entries.some(en => en.isIntersecting)) maybeLoadMore(); },
    { root: $('#resultsWrap'), rootMargin: '240px 0px' }).observe($('#loadSentinel'));
}
$('#loadMoreBtn').onclick = () => loadPage();

function statusText() {
  const s = search;
  if (!s) return '';
  if (s.loading) return `已找到 ${s.items.length} 首 · 正在加载第 ${s.page} 页…`;
  if (!s.items.length) return '';
  return `共 ${s.items.length} 首` + (s.done ? '' : ' · 滚动到底自动加载更多');
}
function updateLoadMoreUI() {
  const box = $('#loadMore'), s = search;
  if (view.type !== 'search' || !s) { box.hidden = true; return; }
  box.hidden = false;
  const st = $('#loadMoreState');
  if (s.loading) st.innerHTML = `<span class="spin"></span>正在加载更多… 已找到 ${s.items.length} 首`;
  else if (s.done && s.items.length) st.textContent = s.page >= MAX_PAGE ? `已加载前 ${MAX_PAGE} 页，换个关键词能找到更多` : '已经到底啦';
  else st.textContent = '';
  $('#loadMoreBtn').hidden = ioSupported || s.done;
}
function setStatus(busy, text) {
  $('#searchStatus').innerHTML = (busy ? '<span class="spin"></span>' : '') + esc(text || '');
}

/* ================================================================== */
/* playback + Web Audio visualizer                                     */
/* ================================================================== */
let audioCtx = null, analyser = null, srcNode = null, vizData = null, vizRAF = null;

function ensureAudioGraph() {
  if (audioCtx) return;
  const AC = window.AudioContext || window.webkitAudioContext;
  audioCtx = new AC();
  srcNode = audioCtx.createMediaElementSource(audio);
  analyser = audioCtx.createAnalyser();
  analyser.fftSize = 128;
  analyser.smoothingTimeConstant = 0.8;
  srcNode.connect(analyser);
  analyser.connect(audioCtx.destination);
  vizData = new Uint8Array(analyser.frequencyBinCount);
  drawViz();
}

/* a saved track has no token (the server may have restarted, URLs expire): find it again on its source */
async function resolveTrack(key) {
  const t = tracks.get(key);
  if (!t) return null;
  if (t.token || t.local) return t;
  try {
    const res = await fetch('/api/resolve', {
      method: 'POST', headers: { 'Content-Type': 'application/json' },
      body: JSON.stringify({ source: t.source, song_name: t.song_name, singers: t.singers, id: t.id }),
    });
    const data = await res.json();
    if (!res.ok || data.error || !data.token) { toast(data.error || '没有找到这首歌曲，可能已下架'); return null; }
    Object.assign(t, { token: data.token, album: data.album || t.album, ext: data.ext || t.ext,
                       file_size: data.file_size || t.file_size, duration: data.duration || t.duration,
                       cover_url: data.cover_url || t.cover_url, has_lyric: data.has_lyric, lossless: data.lossless });
    return t;
  } catch (err) {
    toast('重新定位曲目失败，请稍后重试');
    return null;
  }
}

async function play(key) {
  const t = tracks.get(key);
  if (!t) return;
  if (!localPlayable(t)) { toast(`浏览器不支持 ${t.ext.toUpperCase()} 格式，无法播放《${t.song_name}》`); return; }
  const seq = ++playSeq;
  currentKey = key;
  if (queue.includes(key)) detachedIdx = null;
  ensureAudioGraph();
  if (audioCtx.state === 'suspended') audioCtx.resume();
  setNowPlaying(t);
  updatePlayingRows();
  scheduleQueueRender();
  let live = t;
  if (!t.local && !t.token) {   // a library file plays straight from the disk; an online one needs a token
    live = await resolveTrack(key);
    if (!live || seq !== playSeq) return;
  }
  audio.src = t.local ? t.url : `/api/stream/${live.token}`;
  audio.play().catch((err) => { if (err.name === 'NotAllowedError' && seq === playSeq) toast('浏览器拦截了播放，点一下播放按钮'); });
  loadLyrics(live);
}

function togglePlay() {
  if (!currentKey) { const k = queue.find(x => localPlayable(tracks.get(x))); if (k) play(k); return; }
  if (audio.paused) { if (audioCtx && audioCtx.state === 'suspended') audioCtx.resume(); audio.play(); }
  else audio.pause();
}

/* playing a row makes its list the queue (like QQ音乐: the whole list plays, starting from that song) */
function playInView(key) {
  const ctxId = view.type === 'search' ? (search ? search.id : null) : view.id;
  const same = queueCtx && queueCtx.kind === view.type && queueCtx.id === ctxId;
  if (!same) { queue = currentViewKeys().slice(); queueCtx = { kind: view.type, id: ctxId }; detachedIdx = null; }
  scheduleQueueRender();
  play(key);
}

function setNowPlaying(t) {
  $('#player').dataset.empty = 'false';
  $('#npTitle').textContent = t.song_name;
  $('#npArtist').textContent = t.singers;
  const cv = $('#npCover');
  cv.innerHTML = '<div class="np-cover-fallback">♪</div>';
  const src = coverSrc(t);
  if (src) {
    const img = new Image();
    img.onload = () => { if (currentKey !== t.key) return; cv.innerHTML = ''; cv.appendChild(img); };
    img.onerror = () => coverError(img);
    img.src = src;
  }
  document.title = `${t.song_name} - ${t.singers} · 声轨`;
  refreshLikeUI();
  try {   // OS "now playing" info + hardware media keys
    if ('mediaSession' in navigator) {
      navigator.mediaSession.metadata = new MediaMetadata({ title: t.song_name, artist: t.singers, album: t.album });
    }
  } catch (err) { /* not supported */ }
}

/* play mode: list loop → repeat one → shuffle, persisted across reloads (icons from Lucide) */
const MODE_META = {
  list: { title: '列表循环', next: 'one',
    icon: `<svg viewBox="0 0 24 24"><path d="m17 2 4 4-4 4" fill="none" stroke="currentColor" stroke-width="2" stroke-linecap="round" stroke-linejoin="round"/><path d="M3 11v-1a4 4 0 0 1 4-4h14" fill="none" stroke="currentColor" stroke-width="2" stroke-linecap="round" stroke-linejoin="round"/><path d="m7 22-4-4 4-4" fill="none" stroke="currentColor" stroke-width="2" stroke-linecap="round" stroke-linejoin="round"/><path d="M21 13v1a4 4 0 0 1-4 4H3" fill="none" stroke="currentColor" stroke-width="2" stroke-linecap="round" stroke-linejoin="round"/></svg>` },
  one: { title: '单曲循环', next: 'shuffle',
    icon: `<svg viewBox="0 0 24 24"><path d="M11 10h1v4" fill="none" stroke="currentColor" stroke-width="2" stroke-linecap="round" stroke-linejoin="round"/><path d="m17 2 4 4-4 4" fill="none" stroke="currentColor" stroke-width="2" stroke-linecap="round" stroke-linejoin="round"/><path d="M3 11v-1a4 4 0 0 1 4-4h14" fill="none" stroke="currentColor" stroke-width="2" stroke-linecap="round" stroke-linejoin="round"/><path d="m7 22-4-4 4-4" fill="none" stroke="currentColor" stroke-width="2" stroke-linecap="round" stroke-linejoin="round"/><path d="M21 13v1a4 4 0 0 1-4 4H3" fill="none" stroke="currentColor" stroke-width="2" stroke-linecap="round" stroke-linejoin="round"/></svg>` },
  shuffle: { title: '随机播放', next: 'list',
    icon: `<svg viewBox="0 0 24 24"><path d="M2 18h1.4c1.3 0 2.5-.6 3.3-1.7l6.1-8.6c.7-1.1 2-1.7 3.3-1.7H22" fill="none" stroke="currentColor" stroke-width="2" stroke-linecap="round" stroke-linejoin="round"/><path d="m18 2 4 4-4 4" fill="none" stroke="currentColor" stroke-width="2" stroke-linecap="round" stroke-linejoin="round"/><path d="M2 6h1.9c1.5 0 2.9.9 3.6 2.2" fill="none" stroke="currentColor" stroke-width="2" stroke-linecap="round" stroke-linejoin="round"/><path d="M22 18h-5.9c-1.3 0-2.6-.7-3.3-1.8l-.5-.8" fill="none" stroke="currentColor" stroke-width="2" stroke-linecap="round" stroke-linejoin="round"/><path d="m18 14 4 4-4 4" fill="none" stroke="currentColor" stroke-width="2" stroke-linecap="round" stroke-linejoin="round"/></svg>` },
};
let playMode = localStorage.getItem('playMode');
if (!MODE_META[playMode]) playMode = 'list';
function renderMode() { $('#modeBtn').innerHTML = MODE_META[playMode].icon; $('#modeBtn').title = MODE_META[playMode].title; }
$('#modeBtn').onclick = () => {
  playMode = MODE_META[playMode].next;
  localStorage.setItem('playMode', playMode);
  renderMode();
  toast(MODE_META[playMode].title);
};
renderMode();

function step(dir) {
  if (!queue.length) return;
  if (playMode === 'shuffle' && dir > 0) {
    const others = queue.filter(k => k !== currentKey && localPlayable(tracks.get(k)));
    if (others.length) { play(others[Math.floor(Math.random() * others.length)]); return; }
  }
  let i = currentKey ? queue.indexOf(currentKey) : -1;
  if (i === -1 && detachedIdx !== null) i = detachedIdx;   // the current track was removed from the queue
  const n = queue.length;
  if (!currentKey || i === -1) { play(queue.find(k => localPlayable(tracks.get(k))) || queue[0]); return; }
  const attached = queue[i] === currentKey;
  let j = attached ? i + dir : (dir > 0 ? i : i - 1);      // detached: the track now at i is already the next one
  let k = ((j % n) + n) % n;
  for (let tries = 1; tries < n && !localPlayable(tracks.get(queue[k])); tries++) {   // a file this browser cannot decode
    k = dir > 0 ? (k + 1) % n : (k - 1 + n) % n;
  }
  play(queue[k]);
}

function removeFromQueue(key) {
  const i = queue.indexOf(key);
  if (i === -1) return;
  queue.splice(i, 1);
  if (key === currentKey) detachedIdx = i;
  else if (detachedIdx !== null && i < detachedIdx) detachedIdx--;
  if (queueCtx && queueCtx.kind === 'search') queueCtx = { kind: 'free' };   // a hand-edited queue stays as edited
  scheduleQueueRender();
}
function addKeysToQueue(keys) {
  let n = 0;
  keys.forEach(k => { if (!queue.includes(k)) { queue.push(k); n++; } });
  if (n) queueCtx = { kind: 'free' };
  scheduleQueueRender();
  return n;
}

$('#playBtn').onclick = togglePlay;
$('#prevBtn').onclick = () => step(-1);
$('#nextBtn').onclick = () => step(1);
$('#npLikeBtn').onclick = () => { if (currentKey) toggleLike(currentKey); };
audio.addEventListener('ended', () => {
  if (playMode === 'one') { audio.currentTime = 0; audio.play(); return; }
  step(1);
});
audio.addEventListener('play', () => { $('#player').classList.add('playing'); updatePlayingRows(); scheduleQueueRender(); });
audio.addEventListener('pause', () => { $('#player').classList.remove('playing'); updatePlayingRows(); scheduleQueueRender(); });
audio.addEventListener('error', () => {
  const key = currentKey;
  if (!key || !audio.error || audio.error.code === 1) return;   // 1 = a newer load replaced this one
  const t = tracks.get(key);
  if (t && !t.local && !retried.has(key)) {   // token expired (server restart) or upstream hiccup: locate the track once more
    retried.add(key); t.token = '';
    play(key);
    return;
  }
  if (t && t.local) {   // no token to renew here: the file itself is gone (moved, renamed, deleted) or unreadable
    toast(`无法播放《${t.song_name}》：文件可能已被移动或删除`);
    ensureLibrary(true);
    return;
  }
  toast(`无法播放《${t ? t.song_name : '该曲目'}》`);
});

try {
  if ('mediaSession' in navigator) {
    navigator.mediaSession.setActionHandler('play', togglePlay);
    navigator.mediaSession.setActionHandler('pause', togglePlay);
    navigator.mediaSession.setActionHandler('nexttrack', () => step(1));
    navigator.mediaSession.setActionHandler('previoustrack', () => step(-1));
  }
} catch (err) { /* not supported */ }

/* time + seek */
audio.addEventListener('loadedmetadata', () => { $('#durTime').textContent = fmt(audio.duration); });
audio.addEventListener('timeupdate', () => {
  const d = audio.duration || 0, c = audio.currentTime || 0;
  $('#curTime').textContent = fmt(c);
  const p = d ? (c / d) * 100 : 0;
  $('#seekFill').style.width = p + '%';
  $('#seekKnob').style.left = p + '%';
  syncLyric(c);
});
function fmt(s) { if (!isFinite(s)) return '0:00'; s = Math.floor(s); return `${Math.floor(s / 60)}:${String(s % 60).padStart(2, '0')}`; }

/* progress strip on the player's top edge; dragControl toggles .dragging on the track */
dragControl($('#seekTrack'), (ratio) => { if (audio.duration) audio.currentTime = ratio * audio.duration; });

const volFill = $('#volFill');
const volWrap = document.querySelector('.vol');
audio.volume = 0.75;
let lastVolume = 0.75;
dragControl($('#volTrack'), (ratio) => {
  audio.volume = ratio; audio.muted = false;
  volFill.style.width = (ratio * 100) + '%';
  volWrap.classList.toggle('muted', ratio === 0);
  if (ratio > 0) lastVolume = ratio;
});
$('#muteBtn').onclick = () => {
  if (audio.muted || audio.volume === 0) { audio.muted = false; audio.volume = lastVolume || 0.75; volFill.style.width = (audio.volume * 100) + '%'; volWrap.classList.remove('muted'); }
  else { audio.muted = true; volWrap.classList.add('muted'); }
};

function dragControl(track, onSet) {
  const handle = (e) => {
    const rect = track.getBoundingClientRect();
    const x = (e.touches ? e.touches[0].clientX : e.clientX) - rect.left;
    onSet(Math.min(1, Math.max(0, x / rect.width)));
  };
  let dragging = false;
  const down = (e) => { dragging = true; track.classList.add('dragging'); handle(e); e.preventDefault(); };
  const up = () => { dragging = false; track.classList.remove('dragging'); };
  track.addEventListener('mousedown', down);
  track.addEventListener('touchstart', down, { passive: false });
  window.addEventListener('mousemove', (e) => dragging && handle(e));
  window.addEventListener('touchmove', (e) => dragging && handle(e), { passive: false });
  window.addEventListener('mouseup', up);
  window.addEventListener('touchend', up);
}

/* visualizer */
function drawViz() {
  const canvas = $('#viz'), ctx = canvas.getContext('2d');
  const dpr = window.devicePixelRatio || 1;
  const W = canvas.width = 150 * dpr, H = canvas.height = 36 * dpr;
  const render = () => {
    vizRAF = requestAnimationFrame(render);
    ctx.clearRect(0, 0, W, H);
    const bars = 40;
    let data;
    if (analyser && !audio.paused) { analyser.getByteFrequencyData(vizData); data = vizData; }
    const grad = ctx.createLinearGradient(0, 0, W, 0);
    grad.addColorStop(0, '#FFB46B'); grad.addColorStop(1, '#FF6B9D');
    ctx.fillStyle = grad;
    const gap = 2 * dpr, bw = (W - gap * (bars - 1)) / bars;
    for (let i = 0; i < bars; i++) {
      let v;
      if (data) { v = (data[Math.floor(i * data.length / bars)] / 255); }
      else { v = 0.06 + 0.04 * Math.abs(Math.sin(Date.now() / 600 + i)); }
      const bh = Math.max(2 * dpr, v * H);
      const x = i * (bw + gap), y = (H - bh) / 2;
      const r = Math.min(bw / 2, 2 * dpr);
      roundRect(ctx, x, y, bw, bh, r); ctx.fill();
    }
  };
  render();
}
function roundRect(ctx, x, y, w, h, r) {
  ctx.beginPath();
  ctx.moveTo(x + r, y);
  ctx.arcTo(x + w, y, x + w, y + h, r);
  ctx.arcTo(x + w, y + h, x, y + h, r);
  ctx.arcTo(x, y + h, x, y, r);
  ctx.arcTo(x, y, x + w, y, r);
  ctx.closePath();
}

/* ================================================================== */
/* play queue panel                                                    */
/* ================================================================== */
let queueRAF = 0;
function scheduleQueueRender() {
  if (queueRAF) return;
  queueRAF = requestAnimationFrame(() => { queueRAF = 0; renderQueue(); });
}
function queueMarkup(key, i) {
  const t = tracks.get(key);
  if (!t) return null;
  const src = coverSrc(t);
  return `<span class="q-idx">${i + 1}</span><div class="q-cover">${src ? `${coverImg(src, 'loading="lazy" ')}<span class="ph" style="display:none">♪</span>` : '<span class="ph">♪</span>'}</div>` +
    `<div class="q-text"><div class="n">${esc(t.song_name)}</div><div class="a">${esc(t.singers)}</div></div>` +
    `<span class="q-dur">${esc(fmtDur(t.duration))}</span><button type="button" class="q-rm" title="移出队列">${ICON_X}</button>`;
}
function renderQueue() {
  const n = queue.length, label = n > 99 ? '99+' : String(n);
  $('#queueCount').textContent = label;
  $('#tabQueueCount').textContent = label;
  $('#queueSummary').textContent = `共 ${n} 首`;
  const list = $('#queueList'), st = list.scrollTop;
  if (!n) { list.innerHTML = '<li class="q-empty">队列为空<br>在搜索结果或歌单里双击歌曲即可开始播放</li>'; return; }
  const frag = document.createDocumentFragment();
  queue.forEach((key, i) => {
    const html = queueMarkup(key, i);
    if (!html) return;
    const li = document.createElement('li');
    li.className = 'q-item' + (key === currentKey ? ' playing' : '');
    li.innerHTML = html;
    li.onclick = (e) => { if (e.target.closest('.q-rm')) removeFromQueue(key); else play(key); };
    frag.appendChild(li);
  });
  list.innerHTML = ''; list.appendChild(frag);
  list.scrollTop = st;
}
/* streaming results arrive one by one: append instead of rebuilding the whole list each time */
function appendQueueItem(key) {
  const n = queue.length, label = n > 99 ? '99+' : String(n);
  $('#queueCount').textContent = label;
  $('#tabQueueCount').textContent = label;
  $('#queueSummary').textContent = `共 ${n} 首`;
  const list = $('#queueList');
  const empty = list.querySelector('.q-empty');
  if (empty) empty.remove();
  const html = queueMarkup(key, n - 1);
  if (!html) return;
  const li = document.createElement('li');
  li.className = 'q-item';
  li.innerHTML = html;
  li.onclick = (e) => { if (e.target.closest('.q-rm')) removeFromQueue(key); else play(key); };
  const stick = list.scrollHeight - list.scrollTop - list.clientHeight < 40;   // keep the end in view when parked there
  list.appendChild(li);
  if (stick) list.scrollTop = list.scrollHeight;
}
$('#queueClear').onclick = () => {
  if (!queue.length) return;
  queue = currentKey ? [currentKey] : [];
  detachedIdx = null;
  queueCtx = { kind: 'free' };
  scheduleQueueRender();
  toast(currentKey ? '已清空队列（正在播放的保留）' : '已清空队列');
};

/* ================================================================== */
/* side panel: lyrics + queue tabs                                     */
/* ================================================================== */
let activeTab = 'lyrics';
function switchTab(tab) {
  activeTab = tab;
  document.querySelectorAll('.side-tab').forEach(b => b.classList.toggle('active', b.dataset.tab === tab));
  $('#paneLyrics').hidden = tab !== 'lyrics';
  $('#paneQueue').hidden = tab !== 'queue';
}
function setSideOpen(open, tab) {
  if (open && tab) switchTab(tab);
  const panel = $('#sidePanel');
  panel.classList.toggle('open', open);
  document.body.classList.toggle('side-open', open);
  const isOpen = panel.classList.contains('open');
  $('#lyricsToggle').classList.toggle('on', isOpen && activeTab === 'lyrics');
  $('#queueToggle').classList.toggle('on', isOpen && activeTab === 'queue');
  if (open) {
    $('#dlDrawer').classList.remove('open');
    if (activeTab === 'lyrics') scrollActiveLyric();
  }
}
$('#lyricsToggle').onclick = () => setSideOpen(!(sideIsOpen() && activeTab === 'lyrics'), 'lyrics');
$('#queueToggle').onclick = () => setSideOpen(!(sideIsOpen() && activeTab === 'queue'), 'queue');
$('#tabLyrics').onclick = () => switchTab('lyrics');
$('#tabQueue').onclick = () => switchTab('queue');
$('#sideClose').onclick = () => setSideOpen(false);
function sideIsOpen() { return $('#sidePanel').classList.contains('open'); }

/* ================================================================== */
/* lyrics (synced LRC)                                                 */
/* ================================================================== */
let lyricLines = [];   // {t, text}
let lyricActive = -1;
let lyricSeq = 0;

async function loadLyrics(t) {
  const seq = ++lyricSeq;
  lyricLines = []; lyricActive = -1;
  const scroll = $('#lyricsScroll');
  scroll.innerHTML = '<div class="empty">加载歌词…</div>';
  try {
    const url = t.local ? `/api/library/lyric?id=${encodeURIComponent(t.id)}` : `/api/lyric/${t.token}`;   // a library file's .lrc
    const { lyric } = await fetch(url).then(r => r.json());
    if (seq !== lyricSeq) return;
    lyricLines = parseLRC(lyric);
    if (!lyricLines.length) { scroll.innerHTML = '<div class="empty">暂无歌词</div>'; return; }
    scroll.innerHTML = '';
    lyricLines.forEach((l, i) => {
      const d = document.createElement('div');
      d.className = 'lr'; d.dataset.i = i; d.textContent = l.text;
      d.onclick = () => { if (audio.duration) audio.currentTime = l.t; };
      scroll.appendChild(d);
    });
  } catch (err) { if (seq === lyricSeq) scroll.innerHTML = '<div class="empty">暂无歌词</div>'; }
}
function parseLRC(text) {
  if (!text) return [];
  const out = [];
  for (const line of text.split('\n')) {
    const times = [...line.matchAll(/\[(\d{1,2}):(\d{2})(?:[.:](\d{1,3}))?\]/g)];
    const content = line.replace(/\[[^\]]*\]/g, '').trim();
    if (!content) continue;
    for (const m of times) {
      const t = (+m[1]) * 60 + (+m[2]) + (m[3] ? (+('0.' + m[3])) : 0);
      out.push({ t, text: content });
    }
  }
  return out.sort((a, b) => a.t - b.t);
}
function syncLyric(c) {
  if (!lyricLines.length) return;
  let idx = -1;
  for (let i = 0; i < lyricLines.length; i++) { if (lyricLines[i].t <= c + 0.2) idx = i; else break; }
  if (idx === lyricActive) return;
  lyricActive = idx;
  const scroll = $('#lyricsScroll');
  scroll.querySelectorAll('.lr.active').forEach(e => e.classList.remove('active'));
  const el = scroll.querySelector(`.lr[data-i="${idx}"]`);
  if (el) {
    el.classList.add('active');
    if (sideIsOpen() && activeTab === 'lyrics') scrollActiveLyric();
  }
}
function scrollActiveLyric() {
  const scroll = $('#lyricsScroll');
  const el = scroll.querySelector('.lr.active');
  if (el) scroll.scrollTo({ top: el.offsetTop - scroll.clientHeight / 2 + el.clientHeight / 2, behavior: 'smooth' });
}

/* ================================================================== */
/* downloads                                                           */
/* ================================================================== */
let dlCount = 0;
const fab = document.createElement('button');
fab.className = 'dl-fab'; fab.title = '下载列表'; fab.type = 'button';
fab.innerHTML = `${ICON_DL}<span class="badge">0</span>`;
fab.onclick = () => { $('#dlDrawer').classList.toggle('open'); if ($('#dlDrawer').classList.contains('open')) setSideOpen(false); };
document.body.appendChild(fab);
$('#dlClose').onclick = () => $('#dlDrawer').classList.remove('open');

async function startDownload(key, btn) {
  const t = await resolveTrack(key);
  if (!t) return;
  if (btn) btn.classList.add('busy');
  try {
    const res = await fetch('/api/download', {
      method: 'POST', headers: { 'Content-Type': 'application/json' },
      body: JSON.stringify({ token: t.token })
    }).then(r => r.json());
    if (res.error) { toast(res.error); if (btn) btn.classList.remove('busy'); return; }
    const item = addDlItem(t);
    trackDownload(res.download_id, item, btn);
  } catch (err) {
    toast('下载启动失败'); if (btn) btn.classList.remove('busy');
  }
}

function addDlItem(t) {
  const list = $('#dlList');
  const empty = list.querySelector('.dl-empty'); if (empty) empty.remove();
  const li = document.createElement('li');
  li.className = 'dl-item';
  li.innerHTML = `
    <div class="dl-name">${esc(t.song_name)} · ${esc(t.singers)}</div>
    <div class="dl-bar"><i></i></div>
    <div class="dl-stat"><span class="prog">准备中…</span><span class="s"></span></div>`;
  list.prepend(li);
  dlCount++; fab.classList.add('has'); fab.querySelector('.badge').textContent = dlCount;
  return li;
}

function trackDownload(id, item, btn) {
  const es = new EventSource(`/api/download/${id}/progress`);
  es.addEventListener('progress', (ev) => {
    const d = JSON.parse(ev.data);
    const bar = item.querySelector('.dl-bar i');
    const prog = item.querySelector('.prog');
    const s = item.querySelector('.s');
    if (d.status === 'error') {
      item.classList.add('error'); prog.textContent = '失败';
      s.textContent = (d.message || '').slice(0, 24);
      es.close(); if (btn) btn.classList.remove('busy'); return;
    }
    const total = d.total || 0, done = d.downloaded || 0;
    const pct = total ? Math.min(100, done / total * 100) : 0;
    bar.style.width = (total ? pct : 8) + '%';
    prog.textContent = mb(done) + (total ? ' / ' + mb(total) : '');
    if (d.status === 'downloading' && d.speed) s.textContent = mb(d.speed) + '/s';
    if (d.status === 'done') {
      item.classList.add('done');
      bar.style.width = '100%';
      prog.textContent = mb(d.total || done);
      s.textContent = '完成';
      const a = document.createElement('a');
      a.className = 'dl-save'; a.href = `/api/file/${id}`; a.textContent = '↓ 保存到本地';
      a.setAttribute('download', '');
      item.appendChild(a);
      es.close(); if (btn) btn.classList.remove('busy');
      toast('下载完成：' + (d.name || ''));
    }
  });
  es.onerror = () => { es.close(); if (btn) btn.classList.remove('busy'); };
}
function mb(b) { return (b / 1048576).toFixed(1) + 'MB'; }

/* ================================================================== */
/* navigation, shortcuts, misc                                         */
/* ================================================================== */
$('#navSearch').onclick = () => { showView('search'); if (!search) $('#searchInput').focus(); };
$('#navLiked').onclick = () => showView('liked');
$('#navLibrary').onclick = () => showView('library');
$('#brandHome').onclick = () => { showView('search'); $('#searchInput').focus(); };
$('#phAction').onclick = () => { $('#searchInput').focus(); };
$('#newPlaylistBtn').onclick = () => { pendingCollectKey = null; openPlaylistModal('create'); };
$('#importPlaylistBtn').onclick = openImportModal;
$('#importCtaBtn').onclick = openImportModal;
$('#playlistModalForm').addEventListener('submit', submitPlaylistModal);
$('#importModalForm').addEventListener('submit', startImport);

$('#navToggle').onclick = () => {
  if (isNarrow()) document.body.classList.toggle('nav-open');
  else {
    document.body.classList.toggle('nav-closed');
    localStorage.setItem('soundtrack.navClosed', document.body.classList.contains('nav-closed') ? '1' : '0');
  }
};
$('#navBackdrop').onclick = () => document.body.classList.remove('nav-open');
window.addEventListener('resize', () => { if (!isNarrow()) document.body.classList.remove('nav-open'); });

$('#vhPlayAll').onclick = () => { const keys = currentViewKeys(), first = keys.find(k => localPlayable(tracks.get(k))); if (first) playInView(first); };
$('#vhQueueAll').onclick = () => {
  const keys = currentViewKeys();
  if (!keys.length) return;
  const n = addKeysToQueue(keys);
  toast(n ? `已把 ${n} 首加入播放队列` : '这些歌曲都已经在队列里了');
  if (n) setSideOpen(true, 'queue');
};
$('#vhRename').onclick = () => { const pl = store.lists.find(x => x.id === view.id); if (pl) openPlaylistModal('rename', pl); };
$('#vhDelete').onclick = () => { const pl = store.lists.find(x => x.id === view.id); if (pl) confirmDeletePlaylist(pl); };
$('#vhBack').onclick = () => showView('library');

/* local library: with a filter on, "play all" means the matching songs */
const librarySelection = () => libFilterText() ? libraryFilterKeys() : libraryTracks().map(keyOf);
$('#libPlayAll').onclick = () => playLibrary(librarySelection());
$('#libShuffle').onclick = () => playLibrary(librarySelection(), true);
$('#libRefresh').onclick = async () => {
  const lib = await ensureLibrary(true);
  toast(lib.error ? '读取本地音乐失败，服务器没有响应' : `已重新扫描：${lib.albums.length} 张专辑 · ${libraryTracks().length} 首`);
};
$('#libFilter').addEventListener('input', () => { if (view.type === 'library') renderCurrentView(); });

/* hot search tags on the empty state */
document.querySelectorAll('.hot-tag').forEach(btn => {
  btn.onclick = () => { $('#searchInput').value = btn.dataset.q; runSearch(); };
});

let toastTimer = null;
function toast(msg) {
  const el = $('#toast'); el.textContent = msg; el.classList.add('show');
  clearTimeout(toastTimer); toastTimer = setTimeout(() => el.classList.remove('show'), 2600);
}

document.addEventListener('keydown', (e) => {
  const tag = e.target.tagName;
  if (tag === 'INPUT' || tag === 'TEXTAREA' || anyModalOpen()) return;
  // a focused control handles its own Enter/Space
  if ((e.code === 'Space' || e.key === 'Enter') && (tag === 'BUTTON' || tag === 'A')) return;
  if (e.code === 'Space') { e.preventDefault(); togglePlay(); }
  else if (e.code === 'ArrowRight' && e.altKey) step(1);
  else if (e.code === 'ArrowLeft' && e.altKey) step(-1);
  else if (e.code === 'ArrowDown' && !e.altKey) { e.preventDefault(); moveSelection(1); }
  else if (e.code === 'ArrowUp' && !e.altKey) { e.preventDefault(); moveSelection(-1); }
  else if (e.key === 'Enter' && selectedKey) playInView(selectedKey);
  else if (e.key === '/' ) { e.preventDefault(); $('#searchInput').focus(); $('#searchInput').select(); }
});

/* ------------------------------------------------------------------ */
/* boot                                                                */
/* ------------------------------------------------------------------ */
if (localStorage.getItem('soundtrack.navClosed') === '1') document.body.classList.add('nav-closed');
$('#dlList').innerHTML = '<li class="dl-empty">还没有下载任务</li>';
store.liked.forEach(ensureTrack);
store.lists.forEach(l => l.tracks.forEach(ensureTrack));
renderNavState();
renderPlaylistNav();
renderCurrentView();
renderQueue();
loadSources();
ensureLibrary();   // lists the local library in the sidebar; it is read when its view is opened
