'''
Function:
    A modern web-based music search / download / player powered by musicdl.

    The hard, slow part of musicdl is search: for every track it resolves the real
    audio URL (network round-trips), which is why a naive blocking call feels frozen.
    This server never blocks on that. It drives musicdl's per-result `_search` itself,
    watches the shared result list grow, and streams every track to the browser the
    instant it is resolved (Server-Sent Events). A per-source watchdog abandons any
    source that hangs, so one stuck platform can never freeze the whole UI.

    Search is paged: each request resolves one page (PAGE_SIZE tracks) per source, so
    the frontend can keep loading more as the user scrolls. Playlist links are parsed
    in a background job with live progress.

Author:
    Built on top of CharlesPikachu/musicdl.
'''
import collections
import os
import re
import sys
import time
import uuid
import json
import queue
import socket
import ipaddress
import tempfile
import threading
import requests
from urllib.parse import urlparse
from flask import Flask, request, Response, jsonify, send_file, send_from_directory, stream_with_context

from musicdl import musicdl
try:
    import mutagen
except ImportError:    # only needed for the local library (artist / duration / embedded covers)
    mutagen = None


# ---------------------------------------------------------------------------
# configuration
# ---------------------------------------------------------------------------
HERE = os.path.dirname(os.path.abspath(__file__))
STATIC_DIR = os.path.join(HERE, 'static')
# where this player's own downloads go; SOUNDTRACK_DOWNLOADS points it elsewhere (the Mac app
# keeps the folder outside its bundle, next to the music folder)
DOWNLOAD_DIR = os.environ.get('SOUNDTRACK_DOWNLOADS', '').strip() or os.path.join(HERE, 'downloads')
os.makedirs(DOWNLOAD_DIR, exist_ok=True)

# All sources we expose. Only Migu is enabled by default (per requirement);
# the others are one toggle away in the UI.
SUPPORTED_SOURCES = {
    'MiguMusicClient':    {'label': '咪咕音乐', 'short': 'Migu',    'default': True},
    'NeteaseMusicClient': {'label': '网易云音乐', 'short': 'Netease', 'default': False},
    'KuwoMusicClient':    {'label': '酷我音乐', 'short': 'Kuwo',    'default': False},
    'QQMusicClient':      {'label': 'QQ音乐',   'short': 'QQ',      'default': False},
}
SOURCE_ORDER = ['MiguMusicClient', 'NeteaseMusicClient', 'KuwoMusicClient', 'QQMusicClient']

PAGE_SIZE = 10                    # tracks resolved per source, per search page
MAX_PAGE = 50                     # hard cap on how deep the frontend can page
PER_SOURCE_TIMEOUT = 20           # hard cap (seconds) before a hanging source is abandoned
# A page must not wait for the slowest source (Netease / QQ walk long chains of third-party
# APIs and can take 20+ s per track). Once the first source has answered, the page is handed
# to the frontend after PAGE_READY_DELAY seconds and scrolling may request the next page while
# the slow sources keep streaming into this one.
PAGE_READY_DELAY = 6              # seconds after the first source of a page finished
PAGE_READY_MAX = 20               # at the latest this many seconds after the page started
REGISTRY_MAX = 6000               # oldest resolved tracks are dropped beyond this (deep searches re-register every page)
RESOLVE_TIMEOUT = 30              # seconds to wait when re-locating one saved track
STREAM_RESUME_RETRIES = 3         # times a broken upstream audio transfer is resumed from where it stopped
MAX_IMPORT_TRACKS = 1000          # safety cap for a single playlist import
# musicdl creates result folders under work_dir; keep them out of the app directory
WORK_DIR = os.path.join(tempfile.gettempdir(), 'soundtrack-musicdl')
# the local library: the folder musicdl downloads into (next to this app's folder); SOUNDTRACK_LIBRARY
# points it elsewhere
LIBRARY_ROOT = os.path.realpath(os.environ.get('SOUNDTRACK_LIBRARY', '').strip() or os.path.join(
    os.path.dirname(os.path.dirname(HERE)), 'musicdl_outputs'))
RESULT_EXT_TO_MIME = {
    'mp3': 'audio/mpeg', 'flac': 'audio/flac', 'wav': 'audio/wav',
    'm4a': 'audio/mp4', 'aac': 'audio/aac', 'ape': 'audio/x-ape', 'ogg': 'audio/ogg',
    'opus': 'audio/ogg', 'wma': 'audio/x-ms-wma',
}
BROWSER_UA = ('Mozilla/5.0 (Macintosh; Intel Mac OS X 10_15_7) AppleWebKit/537.36 '
              '(KHTML, like Gecko) Chrome/124.0 Safari/537.36')
# where each source's cover art is hosted; sent as Referer when a CDN turns a plain fetch away
SOURCE_REFERER = {'Migu': 'https://music.migu.cn/', 'Netease': 'https://music.163.com/',
                  'Kuwo': 'https://www.kuwo.cn/', 'QQ': 'https://y.qq.com/'}
COVER_MAX_BYTES = 5 * 1024 * 1024    # never return more than this for one cover
COVER_CACHE_BYTES = 64 * 1024 * 1024  # in-memory cache of cover images already fetched
COVER_ATTEMPT_DELAYS = (0, 0.2, 0.5, 1.0)   # pause before each successive attempt on a refused cover
COVER_FINAL_STATUSES = {400, 401, 404, 410}  # the image is simply not there: another attempt cannot help


# ---------------------------------------------------------------------------
# musicdl client manager (one MusicClient, lazily built, holds all sources)
# ---------------------------------------------------------------------------
class ClientManager:
    def __init__(self):
        self._lock = threading.Lock()
        self._mc = None

    def _build(self):
        cfg = {s: {'search_size_per_source': PAGE_SIZE, 'search_size_per_page': PAGE_SIZE,
                   'disable_print': True, 'work_dir': WORK_DIR} for s in SUPPORTED_SOURCES}
        return musicdl.MusicClient(music_sources=list(SUPPORTED_SOURCES.keys()),
                                   init_music_clients_cfg=cfg)

    def client(self, source):
        with self._lock:
            if self._mc is None:
                self._mc = self._build()
        return self._mc.music_clients[source]


MANAGER = ClientManager()
URL_LOCK = threading.Lock()


def page_search_url(client, keyword, page):
    '''URL of a source's `page`-th (1-based) search page. musicdl derives page numbers
    from search_size_per_source, so build a list long enough to reach that page and
    keep its last entry (the list is plain URL construction, no network).'''
    with URL_LOCK:
        client.search_size_per_source = PAGE_SIZE * page
        try:
            urls = client._constructsearchurls(keyword=keyword, rule={}, request_overrides={})
        finally:
            client.search_size_per_source = PAGE_SIZE
    return urls[-1]


# ---------------------------------------------------------------------------
# in-memory registry: token -> resolved track (so play/download need no re-search)
# ---------------------------------------------------------------------------
class TrackRegistry:
    def __init__(self):
        self._lock = threading.Lock()
        self._tracks = {}

    def add(self, song_info, source):
        token = uuid.uuid4().hex[:16]
        client = MANAGER.client(source)
        headers = dict(getattr(client, 'default_download_headers', {}) or {})
        headers.update(dict(getattr(song_info, 'default_download_headers', {}) or {}))
        cookies = dict(getattr(client, 'default_download_cookies', {}) or {})
        cookies.update(dict(getattr(song_info, 'default_download_cookies', {}) or {}))
        with self._lock:
            self._tracks[token] = {
                'song_info': song_info,
                'source': source,
                'headers': headers,
                'cookies': cookies,
            }
            while len(self._tracks) > REGISTRY_MAX:
                self._tracks.pop(next(iter(self._tracks)))
        return token

    def get(self, token):
        with self._lock:
            return self._tracks.get(token)


REGISTRY = TrackRegistry()


class _NullProgress:
    '''A no-op stand-in for rich.Progress so we can call musicdl's `_search`
    without rendering anything to a terminal.'''
    def add_task(self, *a, **k): return 0
    def update(self, *a, **k): pass
    def advance(self, *a, **k): pass
    def __getattr__(self, _): return lambda *a, **k: None


def _track_payload(song_info, token):
    '''Serialize a SongInfo into the minimal JSON the frontend needs.'''
    def s(v):
        return '' if v is None else str(v)
    ext = s(song_info.ext).lower().lstrip('.')
    return {
        'token': token,
        # stable per source; the frontend uses it to dedupe across pages and to re-locate saved tracks
        'id': s(getattr(song_info, 'identifier', '')),
        'source': SUPPORTED_SOURCES.get(s(song_info.source), {}).get('short', s(song_info.source)),
        'source_label': SUPPORTED_SOURCES.get(s(song_info.source), {}).get('label', s(song_info.source)),
        'song_name': s(song_info.song_name) or '未知曲目',
        'singers': s(song_info.singers) or '未知艺人',
        'album': s(song_info.album),
        'ext': ext,
        'file_size': s(song_info.file_size),
        'duration': s(song_info.duration),
        'cover_url': s(song_info.cover_url),
        'has_lyric': bool(getattr(song_info, 'lyric', None)),
        'lossless': ext in {'flac', 'wav', 'ape', 'alac'},
    }


# ---------------------------------------------------------------------------
# streaming search: drive musicdl per result, emit each track as it resolves
# ---------------------------------------------------------------------------
def search_stream(keyword, sources, page=1):
    '''Generator yielding SSE messages. Every source runs concurrently; each
    resolved track is pushed the moment musicdl appends it to its result list.
    Only the requested page is fetched from each source. `page_ready` goes out as soon as the
    fast sources have answered (the slow ones keep streaming until `done`), so the frontend
    can request the next page without waiting for them.'''
    out = queue.Queue()
    seen_identifiers = set()
    seen_lock = threading.Lock()
    active = {'n': 0}

    def emit(event, data):
        out.put(f'event: {event}\ndata: {json.dumps(data, ensure_ascii=False)}\n\n')

    def run_source(source):
        try:
            client = MANAGER.client(source)
            progress = _NullProgress()
            try:
                search_urls = [page_search_url(client, keyword, page)]
            except Exception as err:
                emit('source_error', {'source': source, 'message': str(err)})
                return
            buckets = [[] for _ in search_urls]
            threads = []
            for i, url in enumerate(search_urls):
                t = threading.Thread(
                    target=_safe_search,
                    args=(client, keyword, url, buckets[i], progress),
                    daemon=True,
                )
                t.start()
                threads.append(t)

            deadline = time.time() + PER_SOURCE_TIMEOUT
            cursors = [0] * len(buckets)
            count = 0
            while True:
                drained = _drain(buckets, cursors, source, seen_identifiers, seen_lock, emit)
                count += drained
                alive = any(t.is_alive() for t in threads)
                if not alive or time.time() > deadline:
                    break
                time.sleep(0.12)
            # final flush of anything that landed at the very end
            count += _drain(buckets, cursors, source, seen_identifiers, seen_lock, emit)
            timed_out = any(t.is_alive() for t in threads)
            emit('source_done', {'source': source, 'count': count, 'timed_out': timed_out})
        except Exception as err:
            emit('source_error', {'source': source, 'message': str(err)})
        finally:
            with seen_lock:
                active['n'] -= 1
                if active['n'] == 0:
                    out.put(None)  # sentinel: all sources finished

    valid = [s for s in SOURCE_ORDER if s in sources]
    if not valid:
        yield 'event: done\ndata: {"count": 0}\n\n'
        return

    active['n'] = len(valid)
    for source in valid:
        emit('source_start', {'source': source,
                              'label': SUPPORTED_SOURCES[source]['label']})
        threading.Thread(target=run_source, args=(source,), daemon=True).start()

    total = 0
    started = time.time()
    first_done = None
    ready = False
    while True:
        try:
            msg = out.get(timeout=0.2)
        except queue.Empty:
            msg = ''   # nothing new: just check whether it is time to let the frontend move on
        if msg is None:
            break
        if msg:
            yield msg
            if msg.startswith('event: result'):
                total += 1
            elif msg.startswith(('event: source_done', 'event: source_error')) and first_done is None:
                first_done = time.time()
        if not ready and (first_done is not None and time.time() - first_done >= PAGE_READY_DELAY
                          or time.time() - started >= PAGE_READY_MAX):
            ready = True
            yield f'event: page_ready\ndata: {{"count": {total}}}\n\n'
    if not ready:   # every source answered quickly: the page is complete right away
        yield f'event: page_ready\ndata: {{"count": {total}}}\n\n'
    yield f'event: done\ndata: {{"count": {total}}}\n\n'


def _safe_search(client, keyword, url, bucket, progress):
    try:
        client._search(keyword=keyword, search_url=url, request_overrides={},
                       song_infos=bucket, progress=progress)
    except Exception:
        pass


def _drain(buckets, cursors, source, seen, lock, emit):
    '''Emit every newly-appeared track across all page buckets; dedup by id.'''
    emitted = 0
    for i, bucket in enumerate(buckets):
        while cursors[i] < len(bucket):
            song_info = bucket[cursors[i]]
            cursors[i] += 1
            try:
                ident = (source, str(getattr(song_info, 'identifier', None)))   # ids are only unique per source
                with lock:
                    if ident in seen:
                        continue
                    seen.add(ident)
                token = REGISTRY.add(song_info, source)
                emit('result', _track_payload(song_info, token))
                emitted += 1
            except Exception:
                continue
    return emitted


# ---------------------------------------------------------------------------
# re-locate one track: saved playlists only keep name/singer/id, and download
# URLs expire, so a track is searched again on its own source when it is played
# ---------------------------------------------------------------------------
def _norm(text):
    '''Fold case and drop punctuation/whitespace so "七里香 (Live)" ~= "七里香".'''
    return re.sub(r'[\s\-_·•・,，。.!！?？\'"“”‘’()\[\]{}（）【】<>《》|]+', '', str(text or '')).lower()


def find_track(source, song_name, singers, track_id=''):
    '''Search one page on `source` and pick the track matching a saved record:
    same id when the source still returns it, otherwise the best name/singer match.'''
    client = MANAGER.client(source)
    want_name, want_singer = _norm(song_name), _norm(singers)
    keywords = [f'{song_name} {singers}'.strip()]
    if singers and song_name.strip() != keywords[0]:
        keywords.append(song_name.strip())
    for keyword in keywords:
        if not keyword:
            continue
        bucket = []
        try:
            url = page_search_url(client, keyword, 1)
        except Exception:
            continue
        worker = threading.Thread(target=_safe_search,
                                  args=(client, keyword, url, bucket, _NullProgress()), daemon=True)
        worker.start()
        worker.join(RESOLVE_TIMEOUT)  # fall through with whatever has resolved so far
        if track_id:
            for song_info in bucket:
                if str(getattr(song_info, 'identifier', '')) == str(track_id):
                    return song_info
        best, best_score = None, 0
        for song_info in bucket:
            name, score = _norm(song_info.song_name), 0
            if name == want_name: score += 2
            elif name and (name in want_name or want_name in name): score += 1
            singer = _norm(song_info.singers)
            if want_singer and singer and (singer == want_singer or singer in want_singer or want_singer in singer): score += 2
            if score > best_score:
                best, best_score = song_info, score
        if best_score >= 3:
            return best  # needs at least a singer match plus a partial name match
    return None


# ---------------------------------------------------------------------------
# playlist link import: background job with live progress
# ---------------------------------------------------------------------------
IMPORTS = {}
IMPORT_LOCK = threading.Lock()        # guards IMPORTS
IMPORT_PARSE_LOCK = threading.Lock()  # playlist parsing patches a module attribute, so one at a time


def _set_import(job_id, **fields):
    with IMPORT_LOCK:
        rec = IMPORTS.setdefault(job_id, {})
        rec.update(fields)
        rec['updated'] = time.time()
        for key, value in list(IMPORTS.items()):  # keep the job table bounded
            if value is not rec and value.get('status') != 'running' and time.time() - value.get('updated', 0) > 3600:
                del IMPORTS[key]


def _get_import(job_id):
    with IMPORT_LOCK:
        rec = dict(IMPORTS.get(job_id, {}))
    return rec


class _JobProgress:
    '''Stand-in for rich.Progress inside musicdl's parseplaylist(): every source
    builds one and calls add_task(total=N), then advance() once per parsed track,
    which is exactly what we need to report progress (and nothing gets printed).'''
    def __init__(self, job_id):
        self.job_id, self.tasks = job_id, []

    def __enter__(self): return self
    def __exit__(self, *exc): return False

    def add_task(self, description='', total=None, **kwargs):
        self.tasks.append(type('_Task', (), {'completed': 0, 'total': total})())
        if total: _set_import(self.job_id, total=int(total))
        return len(self.tasks) - 1

    def advance(self, task_id=0, advance=1):
        with IMPORT_LOCK:
            rec = IMPORTS.setdefault(self.job_id, {})
            rec['done'] = min(rec.get('total') or float('inf'), rec.get('done', 0) + advance)
            rec['updated'] = time.time()

    def update(self, *args, **kwargs): pass


def run_playlist_import(job_id, url):
    try:
        song_infos, used = [], None
        with IMPORT_PARSE_LOCK:
            for source in SOURCE_ORDER:  # each client ignores links from other platforms
                client = MANAGER.client(source)
                module = sys.modules[type(client).__module__]
                original, module.Progress = module.Progress, (lambda *a, **k: _JobProgress(job_id))
                try:
                    song_infos = client.parseplaylist(url, request_overrides={'timeout': 20})
                finally:
                    module.Progress = original
                if song_infos:
                    used = source
                    break
        if not song_infos:
            _set_import(job_id, status='error',
                        message='没有解析到歌曲，请确认这是网易云音乐 / QQ音乐 / 酷我音乐 / 咪咕音乐 的歌单链接')
            return
        tracks = []
        for song_info in song_infos[:MAX_IMPORT_TRACKS]:
            try:
                tracks.append(_track_payload(song_info, REGISTRY.add(song_info, used)))
            except Exception:
                continue
        raw_name = os.path.basename(str(getattr(song_infos[0], 'work_dir', '') or ''))
        name = re.sub(r'^\d{4}-\d{2}-\d{2}-\d{2}-\d{2}-\d{2}\s+', '', raw_name).strip()
        orig_total = _get_import(job_id).get('total') or len(song_infos)
        _set_import(job_id, status='done', tracks=tracks,
                    name=name or f"{SUPPORTED_SOURCES[used]['label']}歌单",
                    source_label=SUPPORTED_SOURCES[used]['label'],
                    total=orig_total, done=orig_total)
    except Exception as err:
        _set_import(job_id, status='error', message=str(err) or '导入失败')


# ---------------------------------------------------------------------------
# downloads: chunked, with live progress, using the musicdl-resolved URL
# ---------------------------------------------------------------------------
DOWNLOADS = {}
DL_LOCK = threading.Lock()


def _safe_name(name):
    name = re.sub(r'[\\/:*?"<>|]', '_', name or 'track').strip()
    return name[:120] or 'track'


def run_download(download_id, token):
    entry = REGISTRY.get(token)
    if not entry:
        _set_dl(download_id, status='error', message='曲目已过期，请重新搜索')
        return
    song = entry['song_info']
    url = getattr(song, 'download_url', None)
    if not isinstance(url, str) or not url.startswith('http'):
        _set_dl(download_id, status='error', message='该曲目没有可用的下载地址')
        return

    source = entry['source']
    sub = os.path.join(DOWNLOAD_DIR, SUPPORTED_SOURCES.get(source, {}).get('short', source))
    os.makedirs(sub, exist_ok=True)
    ext = (str(song.ext) or 'mp3').lstrip('.')
    fname = f"{_safe_name(str(song.song_name))} - {_safe_name(str(song.singers))}.{ext}"
    path = os.path.join(sub, fname)

    try:
        with requests.get(url, headers=entry['headers'], cookies=entry['cookies'],
                          stream=True, timeout=(10, 30), verify=False) as resp:
            resp.raise_for_status()
            total = int(float(resp.headers.get('Content-Length', 0) or 0))
            if total <= 0:
                total = int(getattr(song, 'file_size_bytes', 0) or 0)
            _set_dl(download_id, status='downloading', total=total, downloaded=0,
                    name=fname, path=path)
            done = 0
            last = time.time()
            last_bytes = 0
            tmp = path + '.part'
            with open(tmp, 'wb') as fp:
                for chunk in resp.iter_content(chunk_size=256 * 1024):
                    if not chunk:
                        continue
                    fp.write(chunk)
                    done += len(chunk)
                    now = time.time()
                    if now - last >= 0.25:
                        speed = (done - last_bytes) / (now - last)
                        _set_dl(download_id, downloaded=done, total=total, speed=speed)
                        last, last_bytes = now, done
            os.replace(tmp, path)
            _set_dl(download_id, status='done', downloaded=done,
                    total=total or done, speed=0, name=fname, path=path)
    except Exception as err:
        _set_dl(download_id, status='error', message=str(err))


def _set_dl(download_id, **fields):
    with DL_LOCK:
        rec = DOWNLOADS.setdefault(download_id, {})
        rec.update(fields)
        rec['updated'] = time.time()


def _get_dl(download_id):
    with DL_LOCK:
        return dict(DOWNLOADS.get(download_id, {}))


# ---------------------------------------------------------------------------
# local library: the audio files under LIBRARY_ROOT, one folder = one album -- plus the songs this
# player downloaded itself (DOWNLOAD_DIR), listed as if they lay in a folder of the library
# ---------------------------------------------------------------------------
LOCAL_AUDIO_EXT = {'mp3', 'flac', 'wav', 'm4a', 'aac', 'ogg', 'opus', 'ape', 'wma'}
LOCAL_COVER_NAMES = ('cover.jpg', 'cover.jpeg', 'cover.png', 'folder.jpg', 'folder.png', 'front.jpg', 'front.png')
LOCAL_FILE_NAME = re.compile(r'^(\d{1,3})\s*[-–—.]\s*(.+)$')                 # "07 - 风继续吹"
LOCAL_DOWNLOAD_NAME = re.compile(r'\s+-\s*\d{5,}$')                           # "我的地盘 - 600902000006889294"
LOCAL_SESSION_NAME = re.compile(r'^(\d{4})-\d{2}-\d{2}-\d{2}-\d{2}-\d{2}\s+(.+)$')   # musicdl's search folders
LOCAL_ALBUM_NAME = re.compile(r'^(?:(\d{4})\s+)?(?:(EP|演唱会|精选)\s+)?(.+)$', re.I)
LOCAL_MAX_DEPTH = 4                 # artist / album / disc: deeper folders are not looked into
LOCAL_DOWNLOADS = '.downloads'      # the songs this player downloaded itself are "<LOCAL_DOWNLOADS>/<source>/<file>"
LOCAL_DOWNLOADS_LABEL = '播放器下载'  # in the library; a hidden name, so no real folder can claim it
LOCAL_DOWNLOAD_ROOT = os.path.realpath(DOWNLOAD_DIR)
# artist, title and duration come from the files' own tags (mutagen: about 20 ms per big file). The first
# request for the library answers at once without them; a background thread reads them, and the frontend
# keeps asking until an answer says `complete`. Later requests only stat the files.
LOCAL_TAGS = {}                     # path -> {'stamp': (mtime_ns, size), 'artist', 'title', 'seconds', 'picture'}
LOCAL_TAG_LOCK = threading.Lock()
LOCAL_TAG_QUEUE = collections.deque()
LOCAL_TAG_QUEUED = set()
LOCAL_TAG_READER_ON = False


def _under_root(root, path):
    return path == root or path.startswith(root.rstrip(os.sep) + os.sep)


def _library_parts(key):
    '''(the folder a library entry must lie in, its path below it): a song this player downloaded itself is
    "<LOCAL_DOWNLOADS>/<source>/<file>", every other entry is a path relative to LIBRARY_ROOT'''
    if key.startswith(LOCAL_DOWNLOADS + '/'):
        return LOCAL_DOWNLOAD_ROOT, key[len(LOCAL_DOWNLOADS) + 1:]
    return LIBRARY_ROOT, key


def _library_file(key):
    '''The absolute path of the library file named by `key` (see _library_parts); None unless that is an
    audio file really inside the library, so nothing else on disk can be served.'''
    if not key or '\x00' in key:
        return None
    root, rel = _library_parts(key)
    path = os.path.realpath(os.path.join(root, rel))
    if not _under_root(root, path) or os.path.splitext(path)[1].lower().lstrip('.') not in LOCAL_AUDIO_EXT:
        return None
    return path


def _audio_files(root):
    '''[(path relative to `root` with / separators, absolute path)] of the audio files under `root`, sorted'''
    out = []
    if not os.path.isdir(root):
        return out
    base = root.count(os.sep)
    for dirpath, dirnames, filenames in os.walk(root):
        if dirpath.count(os.sep) - base >= LOCAL_MAX_DEPTH:
            dirnames[:] = []
        dirnames[:] = sorted(d for d in dirnames if not d.startswith('.'))
        for fname in filenames:
            if fname.startswith('.') or os.path.splitext(fname)[1].lower().lstrip('.') not in LOCAL_AUDIO_EXT:
                continue
            path = os.path.join(dirpath, fname)
            if _under_root(root, os.path.realpath(path)):
                out.append((os.path.relpath(path, root).replace(os.sep, '/'), path))
    out.sort()
    return out


def _library_files():
    '''[(id, absolute path)] of every library file, sorted: the files under LIBRARY_ROOT by their relative
    path, the songs this player downloaded itself as "<LOCAL_DOWNLOADS>/<source>/<file>"'''
    out = _audio_files(LIBRARY_ROOT)
    if not _under_root(LIBRARY_ROOT, LOCAL_DOWNLOAD_ROOT):     # lies inside the library already: not twice
        out += [(LOCAL_DOWNLOADS + '/' + rel, path) for rel, path in _audio_files(LOCAL_DOWNLOAD_ROOT)]
    return out


def _file_stamp(path):
    try:
        st = os.stat(path)
        return (st.st_mtime_ns, st.st_size)
    except OSError:
        return None


def _pictures_in(audio):
    '''[(mime type, bytes)] of the pictures embedded in a file, as mutagen (not "easy") read it'''
    out = [(pic.mime or 'image/jpeg', pic.data) for pic in getattr(audio, 'pictures', None) or []]
    tags = getattr(audio, 'tags', None)
    if tags is not None:
        getall = getattr(tags, 'getall', None)
        if getall:
            out += [(apic.mime or 'image/jpeg', apic.data) for apic in getall('APIC')]
        for cover in (tags.get('covr') or []):
            out.append(('image/png' if cover.imageformat == 14 else 'image/jpeg', cover.data))
    return out


def _read_tags(path):
    '''artist, title, duration and whether a picture is embedded in an audio file'''
    row = {'artist': '', 'title': '', 'seconds': 0.0, 'picture': False}
    if mutagen is None:
        return row
    try:
        easy = mutagen.File(path, easy=True)
        if easy is not None:
            row['artist'] = str((easy.get('artist') or [''])[0] or '').strip()
            row['title'] = str((easy.get('title') or [''])[0] or '').strip()
            row['seconds'] = float(getattr(easy.info, 'length', 0) or 0)
            pictures = getattr(easy, 'pictures', None)
            row['picture'] = bool(pictures) if pictures is not None else (
                'covr' in (easy.tags or {}) or bool(_pictures_in(mutagen.File(path))))
    except Exception:
        pass
    return row


def _read_queued_tags():
    '''Read the tags of every queued file, one thread at a time.'''
    global LOCAL_TAG_READER_ON
    try:
        while True:
            with LOCAL_TAG_LOCK:
                try:
                    path = LOCAL_TAG_QUEUE.popleft()
                except IndexError:
                    return
                LOCAL_TAG_QUEUED.discard(path)
            row, stamp = _read_tags(path), _file_stamp(path)
            with LOCAL_TAG_LOCK:
                if stamp is None:
                    LOCAL_TAGS.pop(path, None)            # the file is gone
                else:
                    LOCAL_TAGS[path] = dict(row, stamp=stamp)
    finally:   # should the reader ever die, the files still waiting get another one
        with LOCAL_TAG_LOCK:
            LOCAL_TAG_READER_ON = False
            waiting = bool(LOCAL_TAG_QUEUE)
        if waiting:
            _start_tag_reader()


def _start_tag_reader():
    '''Run the background tag reader unless it already runs (it stops by itself when nothing waits).'''
    global LOCAL_TAG_READER_ON
    with LOCAL_TAG_LOCK:
        if LOCAL_TAG_QUEUE and not LOCAL_TAG_READER_ON:
            LOCAL_TAG_READER_ON = True
            threading.Thread(target=_read_queued_tags, daemon=True).start()


def _cached_tags(path):
    '''The tags of `path` when they are cached and the file has not changed since; else None (and the
    file is lined up for the background reader).'''
    stamp = _file_stamp(path)
    with LOCAL_TAG_LOCK:
        row = LOCAL_TAGS.get(path)
        if row is not None and stamp is not None and tuple(row['stamp']) == stamp:
            return row
        if stamp is not None and path not in LOCAL_TAG_QUEUED:
            LOCAL_TAG_QUEUED.add(path)
            LOCAL_TAG_QUEUE.append(path)
        waiting = bool(LOCAL_TAG_QUEUE)
    if waiting:
        _start_tag_reader()
    return None


def _album_header(folder):
    '''The album in `folder` (an id without the file name; '' for files lying loose in the library root):
    its id, title, year, kind and artist, as far as the folder names tell.'''
    header = {'id': folder, 'title': '未整理', 'kind': '', 'year': '', 'artist': '', 'tracks': []}
    if not folder:
        return header
    name = folder.rsplit('/', 1)[-1]
    parts = folder.split('/')
    session = LOCAL_SESSION_NAME.match(name)          # musicdl's own "2026-12-14-00-57-05 七里香" folders
    album = LOCAL_ALBUM_NAME.match(name)               # "1979 情人箭", "1998 EP 这些年来", "2000 演唱会 热情演唱会"
    if folder.startswith(LOCAL_DOWNLOADS + '/'):       # what this player downloaded from one music source
        source = next((s['label'] for s in SUPPORTED_SOURCES.values() if s.get('short') == name), name)
        header.update(title=source, kind='下载', artist=LOCAL_DOWNLOADS_LABEL)
    elif session:
        header.update(title=session.group(2).strip() or name, kind='下载', year=session.group(1))
    elif album:
        header.update(title=album.group(3).strip() or name, kind=(album.group(2) or '').upper(), year=album.group(1) or '')
    else:
        header['title'] = name
    if len(parts) >= 2 and not parts[-2].endswith('MusicClient'):   # above musicdl's search folders sits a source, not an artist
        header['artist'] = header['artist'] or (parts[0] if len(parts) > 2 else parts[-2])   # "歌手/专辑/…": the artist is the top folder
    return header


def _library_track(rel, path, album, row, order):
    stem = rel.rsplit('/', 1)[-1].rsplit('.', 1)[0]
    named = LOCAL_FILE_NAME.match(stem)
    # run_download names the files it saves "<song> - <singers>"; they do not always carry tags
    song, singer = (stem.rsplit(' - ', 1) if not named and rel.startswith(LOCAL_DOWNLOADS + '/') and ' - ' in stem
                    else ('', ''))
    row = row or {}
    seconds = row.get('seconds') or 0
    if not 0 < seconds < 24 * 3600:
        seconds = 0
    return {
        'id': rel, 'source': 'local', 'source_label': '本地',
        'song_name': named.group(2).strip() if named else (row.get('title') or song or LOCAL_DOWNLOAD_NAME.sub('', stem)),
        'singers': row.get('artist') or singer or album.get('artist') or '未知歌手',
        'album': album['title'], 'ext': os.path.splitext(rel)[1].lstrip('.').lower(),
        'duration': time.strftime('%H:%M:%S', time.gmtime(seconds)) if seconds else '',
        'file_size': '%.1fMB' % (os.path.getsize(path) / 1048576.0),
        'lyric': os.path.exists(os.path.splitext(path)[0] + '.lrc'),
        'album_id': album['id'],
        'n': int(named.group(1)) if named else order,
    }


def _library():
    '''The whole library as the frontend lists it: {root, downloads, complete, albums}'''
    albums, pending = {}, 0
    own = not _under_root(LIBRARY_ROOT, LOCAL_DOWNLOAD_ROOT)     # the player's own downloads are listed separately
    for rel, path in _library_files():
        folder = rel.rsplit('/', 1)[0] if '/' in rel else ''
        album = albums.get(folder)
        if album is None:
            album = albums[folder] = _album_header(folder)
        row = _cached_tags(path)
        if row is None:
            pending += 1
        album['tracks'].append(_library_track(rel, path, album, row, len(album['tracks']) + 1))
        if row:
            album['art'] = album.get('art') or row['picture']
            album['singer'] = album.get('singer') or row['artist']
    out = []
    def order(folder):   # albums by artist, a musicdl download batch behind them, loose files last
        a = albums[folder]
        return (folder == '', a['kind'] == '下载', a.get('artist') or a.get('singer') or '', folder)
    for folder in sorted(albums, key=order):
        album = albums.pop(folder)
        album['tracks'].sort(key=lambda t: (t['n'], t['id']))
        root, rel = _library_parts(folder)
        folder_path = os.path.join(root, rel)
        album['cover'] = (album.pop('art', False) or
                          any(os.path.isfile(os.path.join(folder_path, n)) for n in LOCAL_COVER_NAMES))
        album['artist'] = album['artist'] or album.pop('singer', '') or (album['tracks'][0]['singers'] if album['tracks'] else '')
        out.append(album)
    complete = pending == 0
    if complete:     # a final answer: each track says whether its album has a cover, so the frontend never
        for album in out:   # asks for one that is not there
            for track in album['tracks']:
                track['cover'] = album['cover']
    return {'root': LIBRARY_ROOT, 'downloads': LOCAL_DOWNLOAD_ROOT if own else '', 'complete': complete,
            'albums': out}


def _embedded_cover(path):
    '''(mime type, bytes) of the largest picture embedded in an audio file, or None'''
    if mutagen is None:
        return None
    try:
        pictures = _pictures_in(mutagen.File(path))
    except Exception:
        return None
    return max(pictures, key=lambda pic: len(pic[1]), default=None)


# ---------------------------------------------------------------------------
# Flask app + routes
# ---------------------------------------------------------------------------
app = Flask(__name__, static_folder=None)
requests.packages.urllib3.disable_warnings()


@app.route('/')
def index():
    return send_from_directory(STATIC_DIR, 'index.html')


@app.route('/static/<path:fname>')
def static_files(fname):
    return send_from_directory(STATIC_DIR, fname)


@app.route('/api/sources')
def api_sources():
    return jsonify([
        {'id': sid, 'label': SUPPORTED_SOURCES[sid]['label'],
         'short': SUPPORTED_SOURCES[sid]['short'], 'default': SUPPORTED_SOURCES[sid]['default']}
        for sid in SOURCE_ORDER
    ])


def _page_arg():
    '''Search page number from the query string, clamped to [1, MAX_PAGE].'''
    try:
        page = int(request.args.get('page') or 1)
    except ValueError:
        page = 1
    return max(1, min(page, MAX_PAGE))


@app.route('/api/search')
def api_search():
    keyword = (request.args.get('q') or '').strip()
    raw_sources = (request.args.get('sources') or '').strip()
    sources = [s for s in raw_sources.split(',') if s in SUPPORTED_SOURCES]
    if not sources:
        sources = [s for s in SOURCE_ORDER if SUPPORTED_SOURCES[s]['default']]
    if not keyword:
        return jsonify({'error': '请输入搜索关键词'}), 400
    page = _page_arg()

    @stream_with_context
    def generate():
        yield 'retry: 10000\n\n'
        for msg in search_stream(keyword, sources, page):
            yield msg

    return Response(generate(), mimetype='text/event-stream',
                    headers={'Cache-Control': 'no-cache', 'X-Accel-Buffering': 'no'})


@app.route('/api/resolve', methods=['POST'])
def api_resolve():
    '''Re-locate a track saved in a user playlist (its old token may be gone or expired).'''
    data = request.get_json(force=True, silent=True) or {}
    source = next((s for s, v in SUPPORTED_SOURCES.items() if v['short'] == data.get('source')), None)
    song_name, singers = str(data.get('song_name') or '').strip(), str(data.get('singers') or '').strip()
    if not source or not song_name:
        return jsonify({'error': '缺少曲目信息'}), 400
    song_info = find_track(source, song_name, singers, str(data.get('id') or ''))
    if song_info is None:
        return jsonify({'error': f'没有找到《{song_name}》，可能已下架'}), 404
    return jsonify(_track_payload(song_info, REGISTRY.add(song_info, source)))


@app.route('/api/playlist/import', methods=['POST'])
def api_playlist_import():
    raw = str((request.get_json(force=True, silent=True) or {}).get('url') or '').strip()
    m = re.search(r'https?://[^\s<>"\'）)】\]，。]+', raw)
    url = m.group(0) if m else raw
    parsed = urlparse(url)
    if parsed.scheme not in ('http', 'https') or not parsed.hostname:
        return jsonify({'error': '请输入完整的歌单链接（http/https）'}), 400
    job_id = uuid.uuid4().hex[:16]
    _set_import(job_id, status='running', done=0, total=0, message='', url=url)
    threading.Thread(target=run_playlist_import, args=(job_id, url), daemon=True).start()
    return jsonify({'job_id': job_id})


@app.route('/api/playlist/import/<job_id>')
def api_playlist_import_status(job_id):
    rec = _get_import(job_id)
    if not rec:
        return jsonify({'error': '导入任务不存在或已过期'}), 404
    rec['count'] = len(rec.get('tracks') or [])
    return jsonify(rec)


@app.route('/api/stream/<token>')
def api_stream(token):
    '''Proxy the upstream audio with Range support so <audio> can seek.'''
    entry = REGISTRY.get(token)
    if not entry:
        return 'expired', 404
    song = entry['song_info']
    url = getattr(song, 'download_url', None)
    if not isinstance(url, str) or not url.startswith('http'):
        return 'no audio url', 404

    upstream_headers = dict(entry['headers'])
    range_header = request.headers.get('Range')
    if range_header:
        upstream_headers['Range'] = range_header

    try:
        up = requests.get(url, headers=upstream_headers, cookies=entry['cookies'],
                          stream=True, timeout=(10, 30), verify=False)
    except Exception as err:
        return f'upstream error: {err}', 502

    ext = (str(song.ext) or 'mp3').lstrip('.').lower()
    resp_headers = {
        'Content-Type': RESULT_EXT_TO_MIME.get(ext, 'application/octet-stream'),
        'Accept-Ranges': 'bytes',
        'Cache-Control': 'no-cache',
    }
    for h in ('Content-Length', 'Content-Range'):
        if h in up.headers:
            resp_headers[h] = up.headers[h]

    # where in the file the body we are serving starts (0 unless the browser asked for a range)
    offset = 0
    cr = re.match(r'bytes (\d+)-', up.headers.get('Content-Range') or '')
    if up.status_code == 206 and cr:
        offset = int(cr.group(1))

    def generate():
        '''Relay the upstream body. CDNs do drop long transfers (the browser reads audio at
        playback speed), so when that happens ask for the rest from the position reached
        instead of cutting the song short.'''
        nonlocal up
        sent, retries, skip = 0, 0, 0
        chunks = up.iter_content(chunk_size=64 * 1024)
        try:
            while True:
                try:
                    for chunk in chunks:
                        if skip:                    # an upstream that ignored our range: drop the part already sent
                            skip -= len(chunk)
                            if skip >= 0:
                                continue
                            chunk, skip = chunk[skip:], 0
                        if chunk:
                            sent += len(chunk)
                            yield chunk
                    break
                except requests.exceptions.RequestException as err:
                    app.logger.warning('stream upstream broke after %d bytes (%s)', sent, err)
                    up.close()
                    if retries >= STREAM_RESUME_RETRIES:
                        break
                    retries += 1
                    resume_headers = dict(upstream_headers)
                    resume_headers['Range'] = f'bytes={offset + sent}-'
                    try:
                        nxt = requests.get(url, headers=resume_headers, cookies=entry['cookies'],
                                           stream=True, timeout=(10, 30), verify=False)
                    except Exception as err:
                        app.logger.warning('stream resume failed: %s', err)
                        break
                    if nxt.status_code == 206:
                        up, skip = nxt, 0
                    elif nxt.status_code == 200:
                        up, skip = nxt, offset + sent
                    else:
                        app.logger.warning('stream resume answered %s', nxt.status_code)
                        nxt.close()
                        break
                    chunks = up.iter_content(chunk_size=64 * 1024)
        finally:
            up.close()

    return Response(stream_with_context(generate()), status=up.status_code,
                    headers=resp_headers)


def _header_value(headers, name):
    '''Case-insensitive header lookup: musicdl stores Migu's UA as "User-Agent" and Kuwo's as "user-agent".'''
    for key, value in (headers or {}).items():
        if str(key).lower() == name.lower():
            return value
    return None


def _fetch_cover(url, headers):
    '''One upstream attempt for a cover: (content_type, body) on HTTP 200, the status code on any
    other response, None when the request itself failed.'''
    try:
        up = requests.get(url, headers=headers, timeout=(10, 20), verify=False, stream=True)
    except Exception:
        return None
    try:
        if up.status_code != 200:
            return up.status_code
        chunks, size = [], 0
        for chunk in up.iter_content(chunk_size=64 * 1024):
            size += len(chunk)
            if size > COVER_MAX_BYTES:
                break
            chunks.append(chunk)
        return up.headers.get('Content-Type', 'image/jpeg'), b''.join(chunks)
    except Exception:
        return None
    finally:
        up.close()


# Cover images already fetched, keyed by URL, oldest first. Covers are static, so one successful fetch
# can serve every later request for that image without going back to the CDN.
COVER_CACHE = collections.OrderedDict()
COVER_CACHE_LOCK = threading.Lock()


def _cached_cover(url):
    with COVER_CACHE_LOCK:
        hit = COVER_CACHE.get(url)
        if hit is not None:
            COVER_CACHE.move_to_end(url)
        return hit


def _remember_cover(url, content_type, body):
    with COVER_CACHE_LOCK:
        if url in COVER_CACHE:
            return
        COVER_CACHE[url] = (content_type, body)
        size = sum(len(cached) for _, cached in COVER_CACHE.values())
        while size > COVER_CACHE_BYTES and len(COVER_CACHE) > 1:
            _, (_, evicted) = COVER_CACHE.popitem(last=False)
            size -= len(evicted)


def _cover_ok(content_type, body, max_age=86400):
    return Response(body, status=200, headers={'Content-Type': content_type,
                                               'Cache-Control': f'public, max-age={max_age}'})


def _cover_response(url, headers, referer=None):
    '''Proxy cover art. The image CDNs now and then refuse a request they would serve fine a moment
    later (Kuwo's answers 418, Migu's 403 -- unrelated to headers or request rate), so a refused fetch
    is tried a few more times with short pauses -- as a browser from the music site's own pages when we
    know that site -- and only a persistent refusal becomes a 404, one that is never cached.'''
    cached = _cached_cover(url)
    if cached is not None:
        return _cover_ok(*cached)
    retry_headers = dict(headers)
    if referer:
        retry_headers.update({'User-Agent': BROWSER_UA, 'Accept': 'image/avif,image/webp,image/*,*/*;q=0.8',
                              'Referer': referer})
    attempts = (headers, retry_headers, headers, retry_headers)[:len(COVER_ATTEMPT_DELAYS)]
    refused = []
    for delay, attempt in zip(COVER_ATTEMPT_DELAYS, attempts):
        if delay:
            time.sleep(delay)
        result = _fetch_cover(url, attempt)
        if isinstance(result, tuple):
            if refused:
                app.logger.warning('cover upstream refused %d time(s), then served: host=%s statuses=%s',
                                   len(refused), urlparse(url).hostname, refused)
            _remember_cover(url, *result)
            return _cover_ok(*result)
        refused.append(result)
        if result in COVER_FINAL_STATUSES:
            break
    app.logger.warning('cover upstream refused: host=%s attempts=%s', urlparse(url).hostname, refused)
    return Response('', status=404, headers={'Cache-Control': 'no-store'})


@app.route('/api/cover/<token>')
def api_cover(token):
    '''Proxy cover art (some hosts block hotlinking / need referer).'''
    entry = REGISTRY.get(token)
    if not entry:
        return '', 404
    url = getattr(entry['song_info'], 'cover_url', None)
    if not isinstance(url, str) or not url.startswith('http'):
        return '', 404
    ua = _header_value(entry['headers'], 'User-Agent') or BROWSER_UA
    source = SUPPORTED_SOURCES.get(entry['source'], {}).get('short')
    return _cover_response(url, {'User-Agent': ua}, SOURCE_REFERER.get(source))


# address ranges an outbound cover fetch must never reach (loopback, LAN, link-local)
BLOCKED_NETWORKS = ['127.0.0.0/8', '10.0.0.0/8', '172.16.0.0/12', '192.168.0.0/16', '169.254.0.0/16',
                    '::1/128', 'fc00::/7', 'fe80::/10']


def _is_private_host(host):
    '''True when `host` is, or resolves to, an address on this machine or the local network.
    Checked with explicit ranges rather than ipaddress.is_private, which also rejects the
    198.18.0.0/15 addresses that "fake-IP" DNS proxies hand out for public hostnames.'''
    candidates = []
    try:
        candidates.append(ipaddress.ip_address(host))
    except ValueError:
        try:
            candidates = [ipaddress.ip_address(info[4][0]) for info in socket.getaddrinfo(host, None)]
        except Exception:
            return True  # unresolvable: refuse rather than guess
    networks = [ipaddress.ip_network(cidr) for cidr in BLOCKED_NETWORKS]
    return any(any(addr.version == net.version and addr in net for net in networks) for addr in candidates)


@app.route('/api/cover')
def api_cover_external():
    '''Cover art for tracks restored from a saved playlist (no token until they are played).'''
    url = request.args.get('url') or ''
    parsed = urlparse(url)
    if parsed.scheme not in ('http', 'https') or not parsed.hostname:
        return '', 400
    if _is_private_host(parsed.hostname):
        return '', 400
    return _cover_response(url, {'User-Agent': BROWSER_UA})


@app.route('/api/lyric/<token>')
def api_lyric(token):
    entry = REGISTRY.get(token)
    if not entry:
        return jsonify({'lyric': ''})
    return jsonify({'lyric': getattr(entry['song_info'], 'lyric', '') or ''})


@app.route('/api/download', methods=['POST'])
def api_download():
    data = request.get_json(force=True, silent=True) or {}
    token = data.get('token')
    entry = REGISTRY.get(token)
    if not entry:
        return jsonify({'error': '曲目已过期，请重新搜索'}), 404
    download_id = uuid.uuid4().hex[:16]
    _set_dl(download_id, status='starting', downloaded=0, total=0,
            name=str(entry['song_info'].song_name))
    threading.Thread(target=run_download, args=(download_id, token), daemon=True).start()
    return jsonify({'download_id': download_id})


@app.route('/api/download/<download_id>/progress')
def api_download_progress(download_id):
    @stream_with_context
    def generate():
        yield 'retry: 10000\n\n'
        while True:
            rec = _get_dl(download_id)
            if not rec:
                yield 'event: error\ndata: {"message":"unknown download"}\n\n'
                return
            yield f'event: progress\ndata: {json.dumps(rec, ensure_ascii=False)}\n\n'
            if rec.get('status') in ('done', 'error'):
                return
            time.sleep(0.3)

    return Response(generate(), mimetype='text/event-stream',
                    headers={'Cache-Control': 'no-cache', 'X-Accel-Buffering': 'no'})


@app.route('/api/file/<download_id>')
def api_file(download_id):
    rec = _get_dl(download_id)
    if not rec or rec.get('status') != 'done' or not rec.get('path'):
        return 'not ready', 404
    path = rec['path']
    return send_from_directory(os.path.dirname(path), os.path.basename(path), as_attachment=True)


# --- the local library -------------------------------------------------------------------

@app.route('/api/library')
def api_library():
    '''The albums found under LIBRARY_ROOT (see _library).'''
    return Response(json.dumps(_library(), ensure_ascii=False), mimetype='application/json')


@app.route('/api/library/play')
def api_library_play():
    '''A library file for the <audio> element; Range requests (seeking) are answered with 206.'''
    path = _library_file(request.args.get('id', ''))
    if not path or not os.path.isfile(path):
        return 'no such file', 404
    ext = os.path.splitext(path)[1].lower().lstrip('.')
    return send_file(path, mimetype=RESULT_EXT_TO_MIME.get(ext, 'application/octet-stream'),
                     conditional=True, max_age=0)


@app.route('/api/library/lyric')
def api_library_lyric():
    '''The .lrc lying next to a library file, as the online lyric endpoint would give it.'''
    path = _library_file(request.args.get('id', ''))
    text = ''
    if path:
        lrc = os.path.splitext(path)[0] + '.lrc'
        if os.path.isfile(lrc) and os.path.getsize(lrc) <= 1024 * 1024:
            with open(lrc, 'rb') as fp:
                raw = fp.read()
            for encoding in ('utf-8-sig', 'gb18030'):     # lyric files from Chinese tools are often GBK
                try:
                    text = raw.decode(encoding)
                    break
                except UnicodeDecodeError:
                    continue
            else:
                text = raw.decode('utf-8', errors='replace')
    return jsonify({'lyric': text})


@app.route('/api/library/cover')
def api_library_cover():
    '''The cover of a library album: its cover.jpg, else a picture embedded in one of its files. Cached
    briefly only: a cover replaced on disk shows up after a minute.'''
    album_id = request.args.get('id', '')
    root, rel = _library_parts(album_id)
    folder = os.path.realpath(os.path.join(root, rel))
    if not _under_root(root, folder) or not os.path.isdir(folder):
        return '', 404
    for name in LOCAL_COVER_NAMES:
        cover = os.path.join(folder, name)
        if os.path.isfile(cover):
            return send_file(cover, mimetype='image/png' if name.endswith('.png') else 'image/jpeg',
                             conditional=True, max_age=60)
    for rel, path in _library_files():
        if (rel.rsplit('/', 1)[0] if '/' in rel else '') == album_id:
            key = 'local-cover:%s:%s' % (path, _file_stamp(path))
            cached = _cached_cover(key)
            if cached is not None:
                if cached[1]:
                    return _cover_ok(cached[0], cached[1], 60)
                continue
            picture = _embedded_cover(path)
            if picture is not None and 0 < len(picture[1]) <= COVER_MAX_BYTES:
                _remember_cover(key, picture[0], picture[1])
                return _cover_ok(picture[0], picture[1], 60)
            _remember_cover(key, 'image/jpeg', b'')     # no usable picture: do not read the file again
    return '', 404


def _watch_parent(pid):
    # the Mac app starts this backend as a child process; if the app goes away without stopping
    # us (crash, force quit), we are re-parented and should not linger
    while True:
        time.sleep(1)
        if os.getppid() != pid:
            os._exit(0)


if __name__ == '__main__':
    port = int(os.environ.get('PORT', 5000))
    if os.environ.get('SOUNDTRACK_QUIET'):      # the Mac app keeps the full log in a file instead
        import logging
        logging.getLogger('werkzeug').setLevel(logging.ERROR)
    parent_pid = int(os.environ.get('SOUNDTRACK_PARENT_PID', '0') or 0)
    if parent_pid > 0:
        threading.Thread(target=_watch_parent, args=(parent_pid,), daemon=True).start()
    print(f'\n  🎵  Music player running at  http://127.0.0.1:{port}\n')
    app.run(host='127.0.0.1', port=port, threaded=True, debug=False)
