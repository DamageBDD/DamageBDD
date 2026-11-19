#!/usr/bin/env python3
"""Read-only OpenSky adapter for the LOCAL preview and normalization tests.
This is an independent reference, not proof of native Erlang execution.
The bundled localhost preview is disabled-only. Tests may inject a configuration
and a credential resolver; operating-system environment variables are ignored.
Production settings and vault access are implemented in native ECAI.
"""
from __future__ import annotations
import json
import math
import re
import ssl
import threading
import time
from typing import Any, Callable
from urllib import error, parse, request

DATA_URL = 'https://opensky-network.org/api/states/all'
TOKEN_URL = 'https://auth.opensky-network.org/auth/realms/opensky-network/protocol/openid-connect/token'
MAX_BYTES, MAX_ROWS, MAX_DISPLAY = 12 * 1024 * 1024, 60_000, 12_000


def integer(value: Any) -> bool:
    return isinstance(value, int) and not isinstance(value, bool)


def bounded(value: Any, low: float, high: float) -> int | float | None:
    return value if isinstance(value, (int, float)) and not isinstance(value, bool) and math.isfinite(value) and low <= value <= high else None


def normalize(data: Any, now: int) -> dict:
    if not isinstance(data, dict) or not integer(data.get('time')) or not 946684800 < data['time'] <= now + 30:
        raise ValueError('invalid_provider_schema')
    source_time = data['time']
    states = data.get('states')
    if 'states' not in data:
        raise ValueError('invalid_provider_schema')
    if states is None:
        states = []
    if not isinstance(states, list) or len(states) > MAX_ROWS:
        raise ValueError('invalid_provider_schema')
    unique = {}
    for row in states:
        if not isinstance(row, list) or len(row) < 11:
            continue
        ident, callsign, _, pos_time, contact, lon, lat, alt, ground, speed, heading = row[:11]
        if not isinstance(ident, str) or not re.fullmatch('[0-9a-fA-F]{6}', ident) or not integer(contact) or not 946684800 < contact <= source_time + 5 or type(ground) is not bool:
            continue
        ident = ident.lower()
        name = re.sub('[^a-zA-Z0-9 -]', '', callsign.strip())[:16] if isinstance(callsign, str) and len(callsign.encode()) <= 64 else ''
        item = dict(icao24=ident, callsign=name, time_position=pos_time if integer(pos_time) and 946684800 < pos_time <= source_time + 5 else None,
                    last_contact=contact, longitude=bounded(lon, -180, 180), latitude=bounded(lat, -90, 90),
                    altitude_m=bounded(alt, -1000, 30000), on_ground=ground, velocity_mps=bounded(speed, 0, 1500), heading_deg=bounded(heading, 0, 360))
        if ident not in unique or item['last_contact'] > unique[ident]['last_contact']:
            unique[ident] = item
    recent = [a for a in unique.values() if source_time - a['last_contact'] <= 120]
    airborne = [a for a in recent if not a['on_ground']]
    positioned = [a for a in airborne if a['latitude'] is not None and a['longitude'] is not None and a['time_position'] is not None and source_time - a['time_position'] <= 120]
    positioned.sort(key=lambda a: (-a['time_position'], a['icao24']))
    aircraft = [{k: v for k, v in a.items() if k != 'on_ground'} for a in positioned[:MAX_DISPLAY]]
    return dict(time=source_time, received_at=now, counts=dict(valid_unique_states=len(unique), recent_observations=len(recent),
                airborne_observed=len(airborne), positioned_airborne=len(positioned), ground_observed=sum(a['on_ground'] for a in recent),
                stale_contacts_excluded=len(unique)-len(recent)), aircraft=aircraft, truncated=len(positioned)>MAX_DISPLAY, display_limit=MAX_DISPLAY, freshness_filter_s=120)


def public(snapshot: dict | None, error_code: str | None, next_poll: int | None, now: int) -> dict:
    age = max(0, now-snapshot['time']) if snapshot is not None else None
    if snapshot is None:
        status = error_code if error_code in ('starting', 'disabled', 'license_required') else 'unavailable'
    elif age > 1800:
        status = 'stale'
    elif error_code is not None:
        status = 'degraded'
    else:
        status = 'cached' if age > 120 else 'live'
    result = dict(schema='ecai-flight-traffic/v1', status=status, provider='OpenSky Network', scope='global provider coverage; not a worldwide total',
                  source_url='https://opensky-network.org', server_time=now, snapshot_age_s=age, next_poll_at=next_poll,
                  snapshot=snapshot, dispatch_enabled=False, routing_linked=False)
    if error_code not in (None, 'disabled', 'license_required', 'starting'):
        result['error_code'] = error_code
    return result


def retry_after(headers, default: int) -> int:
    result = default
    for key, value in headers.items():
        if key.lower() in ('retry-after', 'x-rate-limit-retry-after-seconds'):
            try:
                result = min(172800, max(result, int(value.strip())))
            except (ValueError, AttributeError):
                pass
    return result


DEFAULT_CONFIG = dict(enabled=False, license_confirmed=False, auth_mode='oauth2',
                      client_id='', credential_ref='', poll_seconds=120)


def gate(config: dict | None = None) -> str:
    config = config or DEFAULT_CONFIG
    if not config.get('enabled'):
        return 'disabled'
    if not config.get('license_confirmed'):
        return 'license_required'
    if config.get('auth_mode') == 'oauth2' and not (config.get('client_id') and config.get('credential_ref')):
        return 'credentials_required'
    return 'enabled'


class ProviderFailure(Exception):
    def __init__(self, code: str, delay: int = 0):
        super().__init__(code)
        self.code, self.delay = code, delay


class NoRedirect(request.HTTPRedirectHandler):
    def redirect_request(self, req, fp, code, msg, headers, newurl):
        return None


class TrafficCache:
    """One fetch in flight per process; GET reads never cause upstream traffic."""
    def __init__(self, *, autostart: bool = True, config: dict | None = None,
                 credential_loader: Callable[[str], str] | None = None):
        self._config = {**DEFAULT_CONFIG, **(config or {})}
        if set(self._config) != set(DEFAULT_CONFIG):
            raise ValueError('unexpected_configuration_fields')
        c = self._config
        if type(c['enabled']) is not bool or type(c['license_confirmed']) is not bool:
            raise ValueError('boolean_required')
        if c['auth_mode'] not in ('oauth2', 'anonymous'):
            raise ValueError('invalid_auth_mode')
        for name in ('client_id', 'credential_ref'):
            if not isinstance(c[name], str):
                raise ValueError('invalid_configuration')
        if c['auth_mode'] == 'anonymous' and (c['client_id'] or c['credential_ref']):
            raise ValueError('anonymous_credentials_forbidden')
        minimum = 900 if c['auth_mode'] == 'anonymous' else 120
        if not integer(c['poll_seconds']) or not minimum <= c['poll_seconds'] <= 86400:
            raise ValueError('invalid_poll_interval')
        self._credential_loader = credential_loader
        self._lock = threading.Lock()
        self._stop = threading.Event()
        self._snapshot, self._error, self._next = None, 'starting', None
        self._token, self._expires = '', 0
        self._thread = None
        if autostart:
            self._thread = threading.Thread(target=self._run, daemon=True, name='flight-traffic-cache')
            self._thread.start()

    def stop(self):
        self._stop.set()

    def interval(self) -> int:
        return self._config['poll_seconds']

    def read(self) -> dict:
        mode = gate(self._config)
        with self._lock:
            return public(self._snapshot, self._error, self._next, int(time.time())) if mode == 'enabled' else public(None, mode, None, int(time.time()))

    def _run(self):
        while not self._stop.is_set():
            mode = gate(self._config)
            delay = self.interval() if mode == 'enabled' else 60
            if mode != 'enabled':
                with self._lock:
                    self._snapshot, self._error, self._next = None, mode, None
                self._token, self._expires = '', 0
            else:
                try:
                    data = self._fetch()
                    with self._lock:
                        self._snapshot, self._error = data, None
                except ProviderFailure as exc:
                    delay = max(delay, exc.delay)
                    with self._lock:
                        self._error = exc.code
                except Exception:
                    # Never expose exception URLs, request headers, credentials or bodies.
                    with self._lock:
                        self._error = 'provider_fetch_failed'
                with self._lock:
                    self._next = int(time.time()) + delay
            self._stop.wait(delay)

    @staticmethod
    def _http(url: str, headers: dict | None = None, body: bytes | None = None, max_bytes: int = MAX_BYTES) -> dict:
        if url not in (DATA_URL, TOKEN_URL):
            raise ProviderFailure('upstream_not_allowed')
        h = {'Accept': 'application/json', 'Accept-Encoding': 'identity', 'User-Agent': 'ECAI-Flight-Traffic/3.0 (local reference adapter)'}
        h.update(headers or {})
        if body is not None:
            h['Content-Type'] = 'application/x-www-form-urlencoded'
        opener = request.build_opener(NoRedirect, request.HTTPSHandler(context=ssl.create_default_context()))
        req = request.Request(url, data=body, headers=h)
        try:
            with opener.open(req, timeout=14) as res:
                if res.status != 200 or res.headers.get('Content-Encoding', 'identity') not in ('', 'identity') or res.headers.get('Content-Range'):
                    raise ProviderFailure('unsupported_provider_response')
                size = res.headers.get('Content-Length')
                if size and int(size) > max_bytes:
                    raise ProviderFailure('provider_response_too_large')
                data = res.read(max_bytes+1)
                if len(data) > max_bytes:
                    raise ProviderFailure('provider_response_too_large')
                return json.loads(data, parse_constant=lambda _: (_ for _ in ()).throw(ValueError('non-finite JSON')))
        except error.HTTPError as exc:
            if exc.code == 429:
                raise ProviderFailure('provider_rate_limited', retry_after(exc.headers, 3600)) from None
            if exc.code == 401:
                raise ProviderFailure('provider_authentication_failed') from None
            if exc.code == 403:
                raise ProviderFailure('provider_access_denied') from None
            raise ProviderFailure('provider_http_error', retry_after(exc.headers, 0)) from None
        except (error.URLError, TimeoutError, OSError):
            raise ProviderFailure('provider_connection_failed') from None
        except (ValueError, TypeError):
            raise ProviderFailure('invalid_provider_json') from None

    def _fetch(self) -> dict:
        mode = gate(self._config)
        if mode != 'enabled':
            raise ProviderFailure(mode)
        ident, secret = '', ''
        if self._config['auth_mode'] == 'oauth2':
            ident = self._config['client_id']
            try:
                secret = self._credential_loader(self._config['credential_ref']) if self._credential_loader else None
            except Exception:
                raise ProviderFailure('credential_store_unavailable') from None
            if not isinstance(secret, str) or not 0 < len(secret.encode()) <= 8192:
                raise ProviderFailure('credential_store_unavailable')
        headers = {}
        if ident:
            if self._expires <= time.time()+60:
                response = self._http(TOKEN_URL, body=parse.urlencode(dict(grant_type='client_credentials', client_id=ident, client_secret=secret)).encode(), max_bytes=65536)
                access, expires = response.get('access_token'), response.get('expires_in')
                if not isinstance(access, str) or not 0 < len(access) < 16384 or not integer(expires) or expires <= 60:
                    raise ProviderFailure('invalid_provider_token')
                self._token, self._expires = access, time.time()+min(expires, 3600)
            headers['Authorization'] = 'Bearer '+self._token
        try:
            data = self._http(DATA_URL, headers)
        except ProviderFailure as exc:
            if exc.code == 'provider_authentication_failed':
                self._token, self._expires = '', 0
            raise
        try:
            return normalize(data, int(time.time()))
        except ValueError:
            raise ProviderFailure('invalid_provider_schema') from None
