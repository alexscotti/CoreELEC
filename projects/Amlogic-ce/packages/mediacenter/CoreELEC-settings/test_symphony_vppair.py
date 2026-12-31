#!/usr/bin/env python3
# Run by the CoreELEC-settings package before it installs symphony-vppair, and
# by hand: python3 test_symphony_vppair.py. Drives the pairing against a fake
# SymphonyVP (a real HTTP server on a free port), a fake Kodi (a dict) and a
# fake kernel parameter directory.
import importlib.machinery
import importlib.util
import json
import os
import socket
import struct
import sys
import tempfile
import threading
import time
from http.server import BaseHTTPRequestHandler, ThreadingHTTPServer

HERE = os.path.dirname(os.path.abspath(__file__))
# the script is loaded as a module: no __pycache__ beside it (package.mk copies scripts/*)
sys.dont_write_bytecode = True
loader = importlib.machinery.SourceFileLoader('vppair', os.path.join(HERE, 'scripts', 'symphony-vppair'))
spec = importlib.util.spec_from_loader('vppair', loader)
vppair = importlib.util.module_from_spec(spec)
loader.exec_module(vppair)

fails = 0
n = 0


def check(cond, what):
    global fails, n
    n += 1
    if cond:
        print('ok   %d %s' % (n, what))
    else:
        fails += 1
        print('FAIL %d %s' % (n, what))


HINTS = {'version': 1, 'scaling': 'none', 'conversion': 'none', 'picture_shift': 'none',
         'dolby_vision': 'standard', 'dolby_vision_direct': True, 'stereo': 'frame_packing',
         'processing': 'on'}
BAND = {'x': 0.0, 'y': 0.1296, 'width': 1.0, 'height': 0.7407}
WHOLE = {'x': 0.0, 'y': 0.0, 'width': 1.0, 'height': 1.0}


class FakeVP:
    """A SymphonyVP's API, as much as the pairing reads."""

    def __init__(self):
        self.product = None             # the name at its HDMI input
        self.visible = dict(WHOLE)
        self.hints = dict(HINTS)
        self.up = True
        self.events = []
        self.followed = []
        self.seq = 0
        self.cond = threading.Condition()
        vp = self

        class H(BaseHTTPRequestHandler):
            def log_message(self, *a):
                pass

            def do_GET(self):
                if not vp.up:
                    self.send_error(503)
                    return
                path, _, query = self.path.partition('?')
                if path == '/api/status':
                    src = {'vendor': 'Symphony', 'product': vp.product, 'type': 0} if vp.product else None
                    body = {'input': {'present': True, 'source': src}, 'geometry': {'visible': vp.visible}}
                elif path == '/api/source_hints':
                    body = vp.hints
                elif path == '/api/events':
                    q = dict(p.split('=', 1) for p in query.split('&') if '=' in p)
                    since = int(q.get('since', 0))
                    with vp.cond:
                        vp.cond.wait_for(lambda: vp.seq > since, min(float(q.get('timeout', 0)), 1.0))
                        body = {'boot_id': 'boot1', 'seq': vp.seq,
                                'events': [e for e in vp.events if e['seq'] > since]}
                else:
                    self.send_error(404)
                    return
                data = json.dumps(body).encode()
                self.send_response(200)
                self.send_header('Content-Type', 'application/json')
                self.send_header('Content-Length', str(len(data)))
                self.end_headers()
                self.wfile.write(data)

            def do_POST(self):
                body = json.loads(self.rfile.read(int(self.headers.get('Content-Length', 0))) or b'{}')
                if self.path != '/api/source/follow' or not vp.up:
                    self.send_error(404)
                    return
                vp.followed.append(body)
                data = b'{"lease_s": 20.0}'
                self.send_response(200)
                self.send_header('Content-Length', str(len(data)))
                self.end_headers()
                self.wfile.write(data)

        self.srv = ThreadingHTTPServer(('127.0.0.1', 0), H)
        self.hp = ('127.0.0.1', self.srv.server_address[1])
        threading.Thread(target=self.srv.serve_forever, daemon=True).start()

    def event(self, **fields):
        with self.cond:
            self.seq += 1
            self.events.append(dict(fields, seq=self.seq))
            self.cond.notify_all()

    def close(self):
        self.srv.shutdown()
        self.srv.server_close()


class FakeKodi:
    def __init__(self, **settings):
        self.up = True
        self.settings = {'videoplayer.symphonyvp': True, 'videoplayer.sourcedirect': False,
                         'coreelec.amlogic.sdr2hdr': False, 'coreelec.amlogic.hdr2sdr': True,
                         'coreelec.amlogic.sdr2dv': False, 'coreelec.amlogic.hdr2dv': False,
                         'coreelec.amlogic.dolbyvisionled': 1,
                         'coreelec.amlogic.dolbyvision.dual.priority': 0,
                         'coreelec.amlogic.dolbyvision.bluray.dualhdr': 0,
                         'coreelec.amlogic.dolbyvision.vs10.sdr8': 5,
                         'coreelec.amlogic.dolbyvision.vs10.sdr10': 5,
                         'coreelec.amlogic.dolbyvision.vs10.hdr10': 2,
                         'coreelec.amlogic.dolbyvision.vs10.hdr10plus': 5,
                         'coreelec.amlogic.dolbyvision.vs10.hdrhlg': 5,
                         'coreelec.amlogic.dolbyvision.vs10.dv': 0}
        self.settings.update(settings)
        self.own = dict(self.settings)
        self.video = False
        self.writes = []

    def get(self, sid):
        return self.settings.get(sid) if self.up else None

    def set(self, sid, value):
        if not self.up or sid not in self.settings:
            return False
        self.settings[sid] = value
        self.writes.append((sid, value))
        return True


    def playing(self):
        return self.video if self.up else None


class Rig:
    def __init__(self, tmp, vps, kodi=None, journal=None, guisettings=None):
        self.tmp = tmp
        self.params = os.path.join(tmp, 'sys', 'module', 'aml_media', 'parameters')
        os.makedirs(self.params, exist_ok=True)
        for name in ('spd_vendor', 'spd_product'):
            p = os.path.join(self.params, name)
            if not os.path.exists(p):
                open(p, 'w').close()
        self.kodi = kodi or FakeKodi()
        self.now = 0.0
        self.tunnel = []
        self.vps = vps

        def fetch(url, body=None, timeout=3):
            if url.startswith('http://webui/'):
                self.tunnel.append(body)
                return {'direct': 1 if body['direct'] else 0, 'on': 0,
                        'film': 1 if body.get('film') else 0, 'film_on': 0}
            return vppair.http_json(url, body, timeout)

        self.pair = vppair.Pair(self.kodi, token='CE-0123456789ab', fetch=fetch,
                                browse=lambda: {vp.hp for vp in self.vps}, clock=lambda: self.now,
                                run_dir=os.path.join(tmp, 'run'),
                                journal=journal or os.path.join(tmp, 'cache', 'journal.json'),
                                spd_glob=os.path.join(tmp, 'sys', 'module', '*', 'parameters', 'spd_product'),
                                webui='http://webui', guisettings=guisettings)

    def tick(self, seconds=5):
        self.now += seconds
        self.pair.tick()

    def read(self, name):
        try:
            with open(os.path.join(self.tmp, 'run', name)) as f:
                return f.read()
        except OSError:
            return None

    def param(self, name):
        with open(os.path.join(self.params, name)) as f:
            return f.read()

    def state(self):
        return json.loads(self.read('state.json'))


def wait_for(cond, seconds=5.0):
    end = time.time() + seconds
    while time.time() < end:
        if cond():
            return True
        time.sleep(0.05)
    return False


def test_pure():
    t = vppair.new_token()
    check(len(t) == 15 and t.startswith('CE-') and t != vppair.new_token(), 'a name of 15 characters, new each time')
    w = vppair.wanted_settings(HINTS, {vppair.DV_MODE: 1})
    check(w['videoplayer.sourcedirect'] is True and w['coreelec.amlogic.hdr2sdr'] is False and
          w['coreelec.amlogic.dolbyvision.vs10.hdr10'] == 5 and w['coreelec.amlogic.dolbyvision.vs10.dv'] == 0,
          'hints become source direct and no conversion')
    check(w[vppair.DV_MODE] == 0, 'a processor that reads standard Dolby Vision: TV-led, from Player-led')
    check(vppair.wanted_settings(HINTS, {vppair.DV_MODE: 2})[vppair.DV_MODE] == 0, '... and from Auto')
    check(w[vppair.DUAL_STREAMS] == 0 and w[vppair.DUAL_BLURAY] == 1,
          'a title with Dolby Vision and HDR10+ both plays as Dolby Vision')
    lldv = dict(HINTS, dolby_vision='lldv')
    wl = vppair.wanted_settings(lldv, {vppair.DV_MODE: 0})
    check(wl[vppair.DV_MODE] == 2 and wl[vppair.DUAL_BLURAY] == 1, 'TV-led with an LLDV-only processor: Auto, Dolby Vision still preferred')
    check(vppair.DV_MODE not in vppair.wanted_settings(lldv, {vppair.DV_MODE: 1}), '... Player-led and Auto are left')
    none = vppair.wanted_settings(dict(HINTS, dolby_vision=None), {vppair.DV_MODE: 1})
    check(vppair.DV_MODE not in none and vppair.DUAL_BLURAY not in none,
          'no Dolby Vision hint: the mode and the preference are left alone')
    check(vppair.wanted_settings({'version': 9}, {}) == {} and vppair.wanted_settings(None, {}) == {},
          'hints it does not know ask for nothing')
    check(vppair.visible_text(BAND) == '0.0000 0.1296 1.0000 0.7407\n', 'the visible file\'s line')
    check(vppair.visible_text(WHOLE) is None and vppair.visible_text(None) is None and
          vppair.visible_text(dict.fromkeys(('x', 'y', 'width', 'height'))) is None,
          'the whole frame, none, or nulls: no file')


def mdns_answer():
    def name(n):
        return b''.join(bytes([len(p)]) + p.encode() for p in n.split('.')) + b'\0'
    srv_rd = struct.pack('>HHH', 0, 0, 8080) + name('symphony-vp-0.local')
    rr = lambda n, t, rd: name(n) + struct.pack('>HHIH', t, 1, 120, len(rd)) + rd
    return (struct.pack('>HHHHHH', 0, 0x8400, 0, 1, 0, 2) +
            rr('_symphonyvp._tcp.local', 12, name('SymphonyVP._symphonyvp._tcp.local')) +
            rr('SymphonyVP._symphonyvp._tcp.local', 33, srv_rd) +
            rr('symphony-vp-0.local', 1, bytes([192, 168, 1, 6])))


def test_mdns():
    check(vppair.parse_answer(mdns_answer()) == {('192.168.1.6', 8080)}, 'an mDNS answer: the address and the port')
    check(vppair.base_url(('192.168.1.6', 80)) == 'http://192.168.1.6' and
          vppair.base_url(('h.local', 8080)) == 'http://h.local:8080', 'the processor\'s URL')


def test_pairing():
    other, mine = FakeVP(), FakeVP()
    with tempfile.TemporaryDirectory() as tmp:
        rig = Rig(tmp, [other, mine])
        try:
            rig.tick()
            check(rig.param('spd_product') == 'CE-0123456789ab' and rig.param('spd_vendor') == 'Symphony',
                  'the box names itself on HDMI')
            check(rig.state()['paired'] is False and rig.kodi.writes == [], 'a processor on the network is not this box\'s: nothing changes')
            other.product = 'CE-ffffffffffff'       # another player feeds the other processor
            mine.product = 'CE-0123456789ab'
            mine.visible = dict(BAND)
            rig.tick()
            st = rig.state()
            check(st['paired'] and st['processor'] == vppair.base_url(mine.hp), 'paired with the processor that reads this box\'s name')
            check(rig.read('paired') == 'SymphonyVP\n', 'the paired file is there for Kodi')
            k = rig.kodi.settings
            check(k['videoplayer.sourcedirect'] is True and k['coreelec.amlogic.hdr2sdr'] is False and
                  k['coreelec.amlogic.dolbyvision.vs10.hdr10'] == 5 and k[vppair.DV_MODE] == 0 and
                  k[vppair.DUAL_BLURAY] == 1,
                  'Kodi\'s settings follow the hints')
            check(sorted(s for s, _ in rig.kodi.writes) == sorted(
                ['videoplayer.sourcedirect', 'coreelec.amlogic.hdr2sdr',
                 'coreelec.amlogic.dolbyvision.vs10.hdr10', vppair.DV_MODE, vppair.DUAL_BLURAY]),
                  'only the settings that differed were written')
            with open(os.path.join(tmp, 'cache', 'journal.json')) as f:
                j = json.load(f)
            check(j['coreelec.amlogic.hdr2sdr'] == {'was': True, 'set': False}, 'each one\'s own value is journalled')
            check(rig.tunnel[-1] == {'direct': True, 'film': False, 'lease_s': 30}, 'the direct Dolby Vision tunnel is asked for with a lease')
            mine.hints = dict(HINTS, dolby_vision_film=True)
            rig.tick(31)
            check(rig.tunnel[-1] == {'direct': True, 'film': True, 'lease_s': 30} and rig.state()['dolby_vision_film'] is True,
                  'a processor that asks for the film\'s own format gets it asked for')
            mine.hints = dict(HINTS)
            rig.tick(31)
            check(rig.tunnel[-1] == {'direct': True, 'film': False, 'lease_s': 30} and rig.state()['dolby_vision_film'] is False,
                  'and withdrawn when it no longer asks')
            check(mine.followed and all(f == {'product': 'CE-0123456789ab', 'name': 'Symphony CoreELEC', 'playing': False} for f in mine.followed) and other.followed == [],
                  'the processor it feeds is told so, and no other')
            check(rig.read('visible') == '0.0000 0.1296 1.0000 0.7407\n', 'the visible file has the processor\'s rectangle')
            # an event moves it at once, without waiting for the next check
            wait_for(lambda: rig.pair.listener and rig.pair.listener.is_alive())
            time.sleep(0.3)
            mine.visible = dict(WHOLE)
            mine.event(type='visible', **WHOLE)
            check(wait_for(lambda: rig.read('visible') is None), 'a visible event for the whole frame removes the file at once')
            mine.visible = dict(BAND)
            mine.event(type='visible', **BAND)
            check(wait_for(lambda: rig.read('visible') is not None), 'and one for a band writes it again')
            # the user changes a setting while paired: it is theirs
            writes = len(rig.kodi.writes)
            rig.kodi.settings['videoplayer.sourcedirect'] = False
            rig.tick()
            rig.tick()
            check(rig.kodi.settings['videoplayer.sourcedirect'] is False and len(rig.kodi.writes) == writes,
                  'a setting the user changes while paired is left alone')
            # the processor changes what it asks for
            mine.hints = dict(HINTS, conversion='as_set', dolby_vision_direct=False)
            rig.tick(31)
            check(rig.kodi.settings['coreelec.amlogic.hdr2sdr'] is True and
                  rig.kodi.settings['coreelec.amlogic.dolbyvision.vs10.hdr10'] == 2,
                  'a hint withdrawn puts those settings back')
            check(rig.tunnel[-1] == {'direct': False}, 'and the tunnel is let go')
            mine.hints = dict(HINTS)
            rig.tick(31)
            check(rig.kodi.settings['coreelec.amlogic.hdr2sdr'] is False, 'asked for again: set again')
            # the input is switched to another source: two misses are ridden out
            mine.product = 'Videocore'
            rig.tick()
            rig.tick()
            check(rig.state()['paired'], 'two checks without the name: still paired')
            rig.tick()
            st = rig.state()
            check(st['paired'] is False, 'three: no longer paired')
            k = rig.kodi.settings
            check(k['coreelec.amlogic.hdr2sdr'] is True and k['coreelec.amlogic.dolbyvision.vs10.hdr10'] == 2 and
                  k[vppair.DV_MODE] == 1, 'the user\'s own settings are back')
            check(k['videoplayer.sourcedirect'] is False, 'the one the user changed stays as they left it')
            check(not os.path.exists(os.path.join(tmp, 'cache', 'journal.json')), 'the journal is gone')
            check(rig.read('visible') is None and rig.tunnel[-1] == {'direct': False}, 'no visible file, no tunnel')
            check(rig.read('paired') is None, 'and no paired file')
            # it comes back
            mine.product = 'CE-0123456789ab'
            rig.tick()
            check(rig.state()['paired'], 'paired again when the name is back')
            # turned off in Kodi
            rig.kodi.settings['videoplayer.symphonyvp'] = False
            rig.tick()
            check(rig.state()['paired'] is False and rig.state()['enabled'] is False and
                  rig.kodi.settings['coreelec.amlogic.hdr2sdr'] is True, 'the Kodi setting off: unpaired, settings back')
            rig.kodi.settings['videoplayer.symphonyvp'] = True
            rig.tick()
            check(rig.state()['paired'], 'on again: paired')
            # the processor goes away
            mine.up = False
            rig.tick(); rig.tick(); rig.tick()
            check(rig.state()['paired'] is False and rig.kodi.settings['coreelec.amlogic.hdr2sdr'] is True,
                  'a processor that stops answering: unpaired, settings back')
        finally:
            rig.pair.host = None
            other.close()
            mine.close()


def test_leftover_journal_and_kodi_away():
    vp = FakeVP()
    with tempfile.TemporaryDirectory() as tmp:
        try:
            # the box went down paired: the journal is still there at the next start
            jpath = os.path.join(tmp, 'cache', 'journal.json')
            os.makedirs(os.path.dirname(jpath))
            with open(jpath, 'w') as f:
                json.dump({'coreelec.amlogic.hdr2sdr': {'was': True, 'set': False},
                           'coreelec.amlogic.dolbyvision.vs10.hdr10': {'was': 2, 'set': 5}}, f)
            kodi = FakeKodi(**{'coreelec.amlogic.hdr2sdr': False, 'coreelec.amlogic.dolbyvision.vs10.hdr10': 3})
            kodi.up = False
            rig = Rig(tmp, [vp], kodi=kodi, journal=jpath)
            rig.tick()
            check(os.path.exists(jpath), 'Kodi not there yet: the journal waits')
            kodi.up = True
            rig.tick()
            check(kodi.settings['coreelec.amlogic.hdr2sdr'] is True, 'a setting left changed by an earlier run is put back')
            check(kodi.settings['coreelec.amlogic.dolbyvision.vs10.hdr10'] == 3, 'one changed since by the user is not')
            check(not os.path.exists(jpath), 'and the journal is gone')
            # Kodi away while paired: nothing is lost, and it is applied when Kodi is back
            vp.product = 'CE-0123456789ab'
            kodi.up = False
            rig.tick()
            check(rig.state()['paired'] and kodi.writes == [('coreelec.amlogic.hdr2sdr', True)],
                  'paired with Kodi away: nothing written')
            kodi.up = True
            rig.tick()
            check(kodi.settings['videoplayer.sourcedirect'] is True, 'Kodi back: the hints are applied')
        finally:
            rig.pair.host = None
            vp.close()


def test_the_journal_outlives_kodi_writing_its_file():
    """Kodi keeps a JSON-RPC change in memory and writes guisettings.xml later:
    a setting put back stays journalled until the file has it."""
    vp = FakeVP()
    vp.product = 'CE-0123456789ab'
    with tempfile.TemporaryDirectory() as tmp:
        gs = os.path.join(tmp, 'guisettings.xml')
        jpath = os.path.join(tmp, 'cache', 'journal.json')

        def disk(mode):
            with open(gs, 'w') as f:
                f.write('<settings version="2">\n    <setting id="%s">%s</setting>\n</settings>\n' % (vppair.DV_MODE, mode))
        try:
            kodi = FakeKodi(**{'videoplayer.sourcedirect': True, 'coreelec.amlogic.hdr2sdr': False,
                               'coreelec.amlogic.dolbyvision.vs10.hdr10': 5,
                               'coreelec.amlogic.dolbyvision.bluray.dualhdr': 1, vppair.DV_MODE: 2})
            disk(2)
            rig = Rig(tmp, [vp], kodi=kodi, journal=jpath, guisettings=gs)
            rig.tick()
            check(kodi.settings[vppair.DV_MODE] == 0 and rig.state()['settings'] ==
                  {vppair.DV_MODE: {'was': 2, 'set': 0}}, 'paired: the mode is TV-led, journalled')
            disk(0)                                 # Kodi wrote its file during the film
            vp.product = 'Videocore'
            rig.tick(); rig.tick(); rig.tick()
            check(kodi.settings[vppair.DV_MODE] == 2, 'unpaired: the mode is back in Kodi')
            with open(jpath) as f:
                j = json.load(f)
            check(j == {vppair.DV_MODE: {'was': 2, 'set': 0, 'restored': True}},
                  'but the file still has the processor\'s value: the journal keeps it')
            # the box loses power now: Kodi starts with what its file holds
            kodi2 = FakeKodi(**dict(kodi.settings, **{vppair.DV_MODE: 0}))
            rig2 = Rig(tmp, [vp], kodi=kodi2, journal=jpath, guisettings=gs)
            rig2.tick()
            check(kodi2.settings[vppair.DV_MODE] == 2, 'after a power cut the journal puts the user\'s own value back')
            check(os.path.exists(jpath), 'and still waits for the file')
            # paired again before Kodi has written: the user's own value is still the one remembered
            vp.product = 'CE-0123456789ab'
            rig2.tick()
            check(kodi2.settings[vppair.DV_MODE] == 0 and rig2.state()['settings'][vppair.DV_MODE] == {'was': 2, 'set': 0},
                  'paired again meanwhile: set again, the own value kept')
            vp.product = None
            rig2.tick(); rig2.tick(); rig2.tick()
            disk(2)                                 # Kodi writes its file
            rig2.tick()
            check(kodi2.settings[vppair.DV_MODE] == 2 and not os.path.exists(jpath),
                  'once Kodi has written the value put back, the journal is gone')
            # put back, then changed by the user before Kodi wrote: theirs
            vp.product = 'CE-0123456789ab'
            disk(2)
            rig2.tick()
            disk(0)
            vp.product = None
            rig2.tick(); rig2.tick(); rig2.tick()
            kodi2.settings[vppair.DV_MODE] = 1
            rig2.tick()
            check(kodi2.settings[vppair.DV_MODE] == 1 and not os.path.exists(jpath),
                  'a value the user sets after it was put back is theirs: nothing is journalled')
        finally:
            rig.pair.host = None
            rig2.pair.host = None
            vp.close()


def test_the_processor_is_told_what_plays():
    vp = FakeVP()
    vp.product = 'CE-0123456789ab'
    with tempfile.TemporaryDirectory() as tmp:
        try:
            rig = Rig(tmp, [vp])
            said = lambda: [b.get('playing') for b in vp.followed]
            rig.tick()
            check(said() == [False], 'paired with nothing playing: said so')
            rig.kodi.video = True
            rig.pair.player_changed()
            check(said() == [False, True], 'a film starts: said at once')
            # between two items of a playlist: no end is told
            rig.kodi.video = False
            check(rig.pair.look() is True and rig.pair.playing is True, 'no video for a moment: not the end yet')
            rig.kodi.video = True
            check(rig.pair.look() is False and rig.pair.playing is True, 'the next item: still playing')
            rig.kodi.video = False
            rig.pair.look()
            rig.now += 2
            rig.pair.player_changed()
            check(said() == [False, True, False], 'the film ended: said')
            rig.kodi.up = False
            rig.tick()
            check(vp.followed[-1] == {'product': 'CE-0123456789ab', 'name': vppair.PLAYER_NAME},
                  'Kodi not there: nothing is said of playing')
            rig.pair.host = None
            n0 = len(vp.followed)
            rig.kodi.up = rig.kodi.video = True
            rig.pair.player_changed()
            check(len(vp.followed) == n0, 'not paired: no one is told')
        finally:
            rig.pair.host = None
            vp.close()


def test_kodi_player_over_the_socket():
    srv = socket.create_server(('127.0.0.1', 0))
    kodi = vppair.Kodi(srv.getsockname())

    def serve():
        for answer in ([{'playerid': 1, 'type': 'video'}], [{'playerid': 0, 'type': 'audio'}], []):
            c, _ = srv.accept()
            req = json.loads(c.recv(4096))
            c.sendall(json.dumps({'jsonrpc': '2.0', 'id': req['id'], 'result': answer}).encode())
            c.close()
        c, _ = srv.accept()
        text = ''.join(json.dumps({'jsonrpc': '2.0', 'method': m, 'params': {}}) for m in
                       ('Player.OnPlay', 'GUI.OnScreensaverActivated', 'Player.OnStop'))
        c.sendall(text[:30].encode())           # one split over two reads
        time.sleep(0.1)
        c.sendall(text[30:].encode())
        c.close()
    threading.Thread(target=serve, daemon=True).start()
    try:
        check([kodi.playing() for _ in range(3)] == [True, False, False], 'a video plays; music and nothing are not one')
        heard = []
        kodi.watch(lambda: heard.append(1))
        check(len(heard) == 2, 'the player\'s start and stop are heard, nothing else')
    finally:
        srv.close()
    check(kodi.playing() is None, 'Kodi not there: not known')


def test_no_spd():
    vp = FakeVP()
    vp.product = 'CE-0123456789ab'
    with tempfile.TemporaryDirectory() as tmp:
        try:
            rig = Rig(tmp, [vp])
            os.remove(os.path.join(rig.params, 'spd_product'))
            rig.tick()
            st = rig.state()
            check(st['paired'] is False and st['can_name_itself'] is False and rig.kodi.writes == [],
                  'a kernel that cannot name the box: no pairing, nothing changed')
        finally:
            vp.close()


test_pure()
test_mdns()
test_pairing()
test_leftover_journal_and_kodi_away()
test_the_journal_outlives_kodi_writing_its_file()
test_the_processor_is_told_what_plays()
test_kodi_player_over_the_socket()
test_no_spd()
print('%d checks, %d failed' % (n, fails))
sys.exit(1 if fails else 0)
