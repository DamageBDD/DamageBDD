#!/usr/bin/env python3
"""Real HTTP regression tests, requiring only Python's standard library.

The server under test runs production erm_subsonic, catalog and Cowboy code.
Tiny local WAVs substitute for a user's music/IPFS materialization. Nothing
loads the ERM desktop, starts MPV or requires an external IPFS daemon.
"""

import base64
import hashlib
import http.client
import json
import os
from pathlib import Path
import shutil
import ssl
import struct
import subprocess
import time
import unittest
import urllib.error
import urllib.parse
import urllib.request
import wave
import xml.etree.ElementTree as ET


NS = {"s": "http://subsonic.org/restapi"}
SECRET = "fixture-secret-7fd9b2a1"
JPEG = base64.b64decode(
    "/9j/4AAQSkZJRgABAQAAAQABAAD/2wBDAAgGBgcGBQgHBwcJCQgKDBQNDAsLDBkSEw8UHRofHh0a"
    "HBwgJC4nICIsIxwcKDcpLDAxNDQ0Hyc5PTgyPC4zNDL/2wBDAQkJCQwLDBgNDRgyIRwhMjIyMjIy"
    "MjIyMjIyMjIyMjIyMjIyMjIyMjIyMjIyMjIyMjIyMjIyMjIyMjIyMjIyMjIyMjIyMjIyMjIyMjIyMjL/"
    "wAARCAABAAEDASIAAhEBAxEB/8QAHwAAAQUBAQEBAQEAAAAAAAAAAAECAwQFBgcICQoL/8QAtRAAAgED"
    "AwIEAwUFBAQAAAF9AQIDAAQRBRIhMUEGE1FhByJxFDKBkaEII0KxwRVS0fAkM2JyggkKFhcYGRolJi"
    "coKSo0NTY3ODk6Q0RFRkdISUpTVFVWV1hZWmNkZWZnaGlqc3R1dnd4eXqDhIWGh4iJipKTlJWWl5"
    "iZmqKjpKWmp6ipqrKztLW2t7i5usLDxMXGx8jJytLT1NXW19jZ2uHi4+Tl5ufo6erx8vP09fb3+"
    "Pn6/8QAHwEAAwEBAQEBAQEBAQAAAAAAAAECAwQFBgcICQoL/8QAtREAAgECBAQDBAcFBAQAAQJ3AAEC"
    "AxEEBSExBhJBUQdhcRMiMoEIFEKRobHBCSMzUvAVYnLRChYkNOEl8RcYGRomJygpKjU2Nzg5OkNERUZ"
    "HSElKU1RVVldYWVpjZGVmZ2hpanN0dXZ3eHl6goOEhYaHiImKkpOUlZaXmJmaoqOkpaanqKmqsrO0"
    "tba3uLm6wsPExcbHyMnK0tPU1dbX2Nna4uPk5ebn6Onq8vP09fb3+Pn6/9oADAMBAAIRAxEAPwDD"
    "ooor1DyT/9k="
)


class SubsonicHTTP(unittest.TestCase):
    process = None
    log = None
    tls_context = None
    root = Path(os.environ["ERM_SUBSONIC_TEST_DIR"])

    @classmethod
    def setUpClass(cls):
        cls.root.joinpath("password").write_text(SECRET + "\n", encoding="utf-8")
        cls.root.joinpath("password").chmod(0o600)
        cls.root.joinpath("cover.jpg").write_bytes(JPEG)
        cls.audio = {}
        for number in range(1, 4):
            path = cls.root / f"tone-{number}.wav"
            with wave.open(str(path), "wb") as handle:
                handle.setparams((1, 2, 8000, 8000, "NONE", "not compressed"))
                handle.writeframes(b"".join(
                    struct.pack("<h", ((i * number * 17) % 24000) - 12000)
                    for i in range(8000)))
            cls.audio[number] = path.read_bytes()
        cls.start_server()

    @classmethod
    def tearDownClass(cls):
        cls.stop_server()

    @classmethod
    def start_server(cls, tls=False):
        cls.root.joinpath("ready.json").unlink(missing_ok=True)
        paths = cls.root.joinpath("runtime.paths").read_text().splitlines()
        args = [os.environ.get("ERL", "erl"), "-noshell", "-noinput", "-pa"]
        args.extend(paths)
        args.extend(["-s", "erm_subsonic_fixture", "serve"])
        cls.log = cls.root.joinpath("server.log").open("ab")
        environment = dict(os.environ, ERM_SUBSONIC_TEST_TLS="1" if tls else "0")
        cls.tls_context = ssl.create_default_context(cafile=str(cls.root / "cert.pem")) if tls else None
        cls.process = subprocess.Popen(args, stdout=cls.log, stderr=subprocess.STDOUT, env=environment)
        deadline = time.monotonic() + 20
        try:
            while time.monotonic() < deadline:
                if cls.process.poll() is not None:
                    raise AssertionError("server exited during startup")
                try:
                    descriptor = json.loads(cls.root.joinpath("ready.json").read_text())
                    cls.port = descriptor["port"]
                    scheme, host = ("https", "localhost") if tls else ("http", "127.0.0.1")
                    cls.base = f"{scheme}://{host}:{cls.port}/rest/"
                    response = cls.call("search3", [("query", ""), ("songCount", "10")])
                    songs = response.get("searchResult3", {}).get("song", [])
                    if len(songs) == 3:
                        cls.songs = songs
                        cls.by_title = {song["title"]: song for song in songs}
                        cls.first = next(song for song in songs if song["title"] == "Drift & <Glow>"
                                         and song["artist"] == "Aether & Co")
                        return
                except (FileNotFoundError, json.JSONDecodeError, OSError, KeyError):
                    pass
                time.sleep(0.05)
            raise AssertionError("catalog did not become available within 20 seconds")
        except Exception as exc:
            cls.stop_server()
            logs = cls.root.joinpath("server.log").read_text(errors="replace")
            raise AssertionError(f"{exc}\n{logs}") from exc

    @classmethod
    def stop_server(cls):
        if cls.process is not None:
            cls.process.terminate()
            try:
                cls.process.wait(timeout=5)
            except subprocess.TimeoutExpired:
                cls.process.kill()
                cls.process.wait(timeout=5)
            cls.process = None
        if cls.log is not None:
            cls.log.close()
            cls.log = None

    @classmethod
    def auth(cls, mode="token", client="ERMIntegration"):
        pairs = [("u", "mobile"), ("v", "1.16.1"), ("c", client)]
        if mode == "token":
            salt = "salt-for-real-http"
            pairs += [("s", salt), ("t", hashlib.md5((SECRET + salt).encode()).hexdigest())]
        elif mode == "plain":
            pairs.append(("p", SECRET))
        elif mode == "hex":
            pairs.append(("p", "enc:" + SECRET.encode().hex()))
        elif mode == "bad":
            pairs.append(("p", "wrong-secret"))
        return pairs

    @classmethod
    def raw(cls, action, params=(), auth="token", fmt="json", method="GET", headers=None,
            client="ERMIntegration"):
        pairs = [] if auth is None else cls.auth(auth, client)
        if fmt is not None:
            pairs.append(("f", fmt))
        pairs.extend(params)
        query = urllib.parse.urlencode(pairs)
        req_headers = dict(headers or {})
        body = None
        url = cls.base + action
        if method == "POST":
            body = query.encode()
            req_headers["Content-Type"] = "application/x-www-form-urlencoded"
        else:
            url += "?" + query
        request = urllib.request.Request(url, body, req_headers, method=method)
        try:
            with urllib.request.urlopen(request, timeout=10, context=cls.tls_context) as result:
                return result.status, result.headers, result.read()
        except urllib.error.HTTPError as result:
            return result.code, result.headers, result.read()

    @classmethod
    def call(cls, action, params=(), **kwargs):
        status, headers, body = cls.raw(action, params, **kwargs)
        if status != 200:
            raise AssertionError(f"{action} HTTP {status}: {body!r}")
        try:
            return json.loads(body)["subsonic-response"]
        except (json.JSONDecodeError, KeyError) as exc:
            raise AssertionError(f"{action}: invalid JSON envelope ({headers.get('Content-Type')}): {body!r}") from exc

    def ok(self, action, params=(), **kwargs):
        response = self.call(action, params, **kwargs)
        self.assertEqual("ok", response["status"], response)
        return response

    def test_01_authentication_variants_and_rejection(self):
        for mode in ("token", "plain", "hex"):
            with self.subTest(mode=mode):
                response = self.ok("ping.view", auth=mode)
                self.assertEqual("1.16.1", response["version"])
        response = self.call("ping", auth="bad")
        self.assertEqual("failed", response["status"])
        self.assertEqual(40, response["error"]["code"])
        response = self.call("getMusicFolders", auth=None)
        self.assertEqual("failed", response["status"])
        self.assertIn(response["error"]["code"], (10, 40))

    def test_02_extension_discovery_and_form_post(self):
        response = self.ok("getOpenSubsonicExtensions", auth=None)
        self.assertTrue(response["openSubsonic"])
        extensions = {entry["name"] for entry in response["openSubsonicExtensions"]}
        self.assertIn("formPost", extensions)
        self.assertNotIn("sonicSimilarity", extensions)
        self.ok("ping", method="POST")
        self.ok("ping.view")

    def test_03_xml_default_and_escaping(self):
        code, headers, body = self.raw("getAlbum", [("id", self.first["albumId"])], fmt=None)
        self.assertEqual(200, code)
        self.assertTrue(headers.get("Content-Type", "").startswith("text/xml"))
        tree = ET.fromstring(body)
        self.assertEqual("ok", tree.get("status"))
        album = tree.find("s:album", NS)
        self.assertIsNotNone(album)
        self.assertEqual("Glass <City>", album.get("name"))
        tracks = album.findall("s:song", NS)
        self.assertEqual(["Drift & <Glow>", "Night 'Path'"], [item.get("title") for item in tracks])
        self.assertEqual("false", tracks[0].get("isDir"))
        self.assertIn(b"&amp;", body)
        self.assertIn(b"&lt;", body)

    def test_04_tag_and_legacy_navigation(self):
        folders = self.ok("getMusicFolders")["musicFolders"]["musicFolder"]
        self.assertEqual(1, len(folders))
        artists = self.ok("getArtists")["artists"]
        self.assertIn("ignoredArticles", artists)
        artists = [a for group in artists["index"] for a in group["artist"]]
        self.assertEqual({"Aether & Co", "Björk Demo"}, {a["name"] for a in artists})
        artist = self.ok("getArtist", [("id", self.first["artistId"])])["artist"]
        self.assertEqual(1, len(artist["album"]))
        album = self.ok("getAlbum", [("id", self.first["albumId"])])["album"]
        self.assertEqual(2, album["songCount"])
        self.assertEqual([1, 2], [song["track"] for song in album["song"]])
        self.assertIsInstance(album["created"], str)
        index = self.ok("getIndexes")["indexes"]
        legacy_artist = next(a for group in index["index"] for a in group["artist"]
                             if a["name"] == "Aether & Co")
        legacy = self.ok("getMusicDirectory", [("id", legacy_artist["id"])])["directory"]
        self.assertTrue(legacy["child"][0]["isDir"])
        directory = self.ok("getMusicDirectory", [("id", legacy["child"][0]["id"])])["directory"]
        self.assertEqual(2, len(directory["child"]))
        self.assertTrue(all(not song["isDir"] for song in directory["child"]))

    def test_05_search_pagination_and_unicode(self):
        ids = []
        for offset in range(4):
            songs = self.ok("search3", [("query", ""), ("artistCount", "0"),
                ("albumCount", "0"), ("songCount", "1"), ("songOffset", str(offset))])["searchResult3"].get("song", [])
            ids.extend(song["id"] for song in songs)
        self.assertEqual(3, len(ids))
        self.assertEqual(3, len(set(ids)))
        self.assertEqual({song["id"] for song in self.songs}, set(ids))
        result = self.ok("search3", [("query", "björk")])["searchResult3"]
        self.assertEqual("Björk Demo", result["artist"][0]["name"])
        result = self.ok("search2", [("query", "Drift")])["searchResult2"]
        self.assertEqual(2, len(result["song"]))
        self.assertNotEqual(result["song"][0]["id"], result["song"][1]["id"])

    def test_06_album_lists_genres_and_random(self):
        albums = self.ok("getAlbumList2", [("type", "alphabeticalByName")])["albumList2"]["album"]
        self.assertEqual(2, len(albums))
        genre = self.ok("getAlbumList2", [("type", "byGenre"), ("genre", "Ambient")])["albumList2"]["album"]
        self.assertEqual(["Glass <City>"], [album["name"] for album in genre])
        year = self.ok("getAlbumList2", [("type", "byYear"), ("fromYear", "2025"),
            ("toYear", "2025")])["albumList2"]["album"]
        self.assertEqual(["Víðá"], [album["name"] for album in year])
        genres = self.ok("getGenres")["genres"]["genre"]
        self.assertEqual({"Ambient", "Electronic"}, {genre["value"] for genre in genres})
        random_songs = self.ok("getRandomSongs", [("size", "2")])["randomSongs"]["song"]
        self.assertEqual(2, len(random_songs))
        self.assertEqual(2, len({song["id"] for song in random_songs}))

    def test_07_stream_and_download_exact_bytes(self):
        expected = self.audio[1]
        for action in ("stream", "download"):
            with self.subTest(action=action):
                code, headers, body = self.raw(action, [("id", self.first["id"]), ("format", "raw")])
                self.assertEqual(200, code)
                self.assertEqual(expected, body)
                self.assertEqual("audio/wav", headers.get("Content-Type").split(";")[0])
                self.assertEqual(str(len(expected)), headers.get("Content-Length"))
                self.assertEqual("bytes", headers.get("Accept-Ranges"))
        self.assertEqual(0, self.ok("getSong", [("id", self.first["id"])])["song"].get("playCount", 0))

    def test_08_ranges_head_and_outside_file(self):
        expected = self.audio[1]
        for header, start, end in (("bytes=0-15", 0, 15), ("bytes=10-", 10, len(expected)-1),
                                   ("bytes=-23", len(expected)-23, len(expected)-1)):
            with self.subTest(header=header):
                code, headers, body = self.raw("stream", [("id", self.first["id"])], headers={"Range": header})
                self.assertEqual(206, code)
                self.assertEqual(expected[start:end+1], body)
                self.assertEqual(f"bytes {start}-{end}/{len(expected)}", headers.get("Content-Range"))
                self.assertEqual(str(end-start+1), headers.get("Content-Length"))
        code, headers, body = self.raw("stream", [("id", self.first["id"])], method="HEAD")
        self.assertEqual(200, code)
        self.assertEqual(b"", body)
        self.assertEqual(str(len(expected)), headers.get("Content-Length"))
        code, headers, _ = self.raw("stream", [("id", self.first["id"])], headers={"Range": "bytes=999999-"})
        self.assertEqual(416, code)
        self.assertEqual(f"bytes */{len(expected)}", headers.get("Content-Range"))

    def test_09_media_errors_and_catalog_scope(self):
        for identifier in ("/etc/passwd", "../../password", self.root.joinpath("password").as_uri(), "not-in-catalog"):
            with self.subTest(identifier=identifier):
                _, headers, body = self.raw("stream", [("id", identifier)])
                self.assertTrue(headers.get("Content-Type", "").startswith("text/xml"))
                response = ET.fromstring(body)
                self.assertEqual("failed", response.get("status"))
                self.assertEqual("70", response.find("s:error", NS).get("code"))
                self.assertNotIn(SECRET.encode(), body)
        _, headers, body = self.raw("stream", [("id", self.first["id"])], auth="bad")
        self.assertTrue(headers.get("Content-Type", "").startswith("text/xml"))
        self.assertEqual("40", ET.fromstring(body).find("s:error", NS).get("code"))

    def test_10_cover_art_and_roles(self):
        art_id = self.first["coverArt"]
        code, headers, body = self.raw("getCoverArt", [("id", art_id)])
        self.assertEqual(200, code)
        self.assertEqual(JPEG, body)
        self.assertEqual("image/jpeg", headers.get("Content-Type").split(";")[0])
        user = self.ok("getUser", [("username", "mobile")])["user"]
        self.assertTrue(user["streamRole"])
        self.assertFalse(user["adminRole"])
        self.assertFalse(user["jukeboxRole"])
        self.assertEqual(50, self.call("getUser", [("username", "another-user")])["error"]["code"])

    def test_11_playlist_order_duplicates_and_update(self):
        second = self.by_title["Night 'Path'"]["id"]
        created = self.ok("createPlaylist", [("name", "Night & Day"), ("songId", self.first["id"]),
            ("songId", second), ("songId", self.first["id"])], method="POST")
        playlist = created["playlist"]
        pid = playlist["id"]
        fetched = self.ok("getPlaylist", [("id", pid)])["playlist"]
        self.assertEqual([self.first["id"], second, self.first["id"]], [song["id"] for song in fetched["entry"]])
        self.ok("updatePlaylist", [("playlistId", pid), ("name", "Changed"),
            ("songIndexToRemove", "1"), ("songIdToAdd", second)], method="POST")
        fetched = self.ok("getPlaylist", [("id", pid)])["playlist"]
        self.assertEqual("Changed", fetched["name"])
        self.assertEqual([self.first["id"], self.first["id"], second], [song["id"] for song in fetched["entry"]])
        self.ok("deletePlaylist", [("id", pid)])
        self.assertEqual(70, self.call("getPlaylist", [("id", pid)])["error"]["code"])

    def test_12_scrobble_now_playing_and_stream_separation(self):
        sid = self.first["id"]
        before = self.ok("getSong", [("id", sid)])["song"].get("playCount", 0)
        self.ok("scrobble", [("id", sid), ("submission", "false")])
        now = self.ok("getNowPlaying")["nowPlaying"].get("entry", [])
        self.assertIn(sid, [entry["id"] for entry in now])
        self.assertEqual(before, self.ok("getSong", [("id", sid)])["song"].get("playCount", 0))
        self.raw("stream", [("id", sid)], headers={"Range": "bytes=0-3"})
        self.assertEqual(before, self.ok("getSong", [("id", sid)])["song"].get("playCount", 0))
        self.ok("scrobble", [("id", sid), ("time", "1700000000123")])
        self.assertEqual(before + 1, self.ok("getSong", [("id", sid)])["song"]["playCount"])

    def test_13_durable_preferences_playlist_and_history(self):
        sid = self.first["id"]
        self.ok("star", [("id", sid)])
        self.ok("setRating", [("id", sid), ("rating", "4")])
        created = self.ok("createPlaylist", [("name", "Survives restart"), ("songId", sid)])
        pid = created["playlist"]["id"]
        count = self.ok("getSong", [("id", sid)])["song"]["playCount"]
        old_ids = {song["id"] for song in self.songs}
        self.stop_server()
        self.start_server()
        self.assertEqual(old_ids, {song["id"] for song in self.songs})
        starred = self.ok("getStarred2")["starred2"].get("song", [])
        self.assertIn(sid, [song["id"] for song in starred])
        song = self.ok("getSong", [("id", sid)])["song"]
        self.assertEqual(4, song["userRating"])
        self.assertEqual(count, song["playCount"])
        playlist = self.ok("getPlaylist", [("id", pid)])["playlist"]
        self.assertEqual("Survives restart", playlist["name"])
        self.assertEqual([sid], [item["id"] for item in playlist["entry"]])
        self.ok("unstar", [("id", sid)])
        self.assertNotIn(sid, [song["id"] for song in self.ok("getStarred2")["starred2"].get("song", [])])

    def test_14_required_parameters_conflicts_and_unknown_operation(self):
        self.assertEqual(10, self.call("getAlbum")["error"]["code"])
        response = self.call("ping", [("p", SECRET)])
        self.assertEqual("failed", response["status"])
        self.assertEqual(43, response["error"]["code"])
        response = self.call("doesNotExist")
        self.assertEqual("failed", response["status"])
        self.assertIn(response["error"]["code"], (0, 70))
        self.ok("ping")

    def test_15_requests_do_not_leak_credentials_in_logs(self):
        self.call("ping", auth="plain")
        self.call("ping", auth="bad")
        logs = self.root.joinpath("server.log").read_bytes()
        self.assertNotIn(SECRET.encode(), logs)
        self.assertNotIn(b"wrong-secret", logs)

    def test_16_oversized_client_cannot_poison_persistent_queue(self):
        sid = self.first["id"]
        self.ok("savePlayQueue", [("id", sid), ("current", sid), ("position", "450")])
        before = self.ok("getPlayQueue")["playQueue"]
        for length in (257, 9000):
            with self.subTest(length=length):
                result = self.call("savePlayQueue", [("id", sid)], client="x" * length)
                self.assertEqual("failed", result["status"])
                self.assertEqual(10, result["error"]["code"])
                self.assertEqual(before, self.ok("getPlayQueue")["playQueue"])
        self.stop_server()
        self.start_server()
        self.assertEqual(before, self.ok("getPlayQueue")["playQueue"])
        self.ok("getSong", [("id", sid)])

    def test_17_invalid_scrobble_times_cannot_poison_history(self):
        sid = self.first["id"]
        before = self.ok("getSong", [("id", sid)])["song"].get("playCount", 0)
        for timestamp in ("9223372036854775807", "253402300800000", "-1"):
            with self.subTest(timestamp=timestamp):
                result = self.call("scrobble", [("id", sid), ("time", timestamp)])
                self.assertEqual("failed", result["status"])
                self.assertEqual(10, result["error"]["code"])
                song = self.ok("getSong", [("id", sid)])["song"]
                self.assertEqual(before, song.get("playCount", 0))
        self.stop_server()
        self.start_server()
        self.assertEqual(before, self.ok("getSong", [("id", sid)])["song"].get("playCount", 0))

    def test_18_empty_or_insecure_secret_does_not_open_listener(self):
        paths = self.root.joinpath("runtime.paths").read_text().splitlines()
        args = [os.environ.get("ERL", "erl"), "-noshell", "-noinput", "-pa"]
        args.extend(paths)
        args.extend(["-s", "erm_subsonic_fixture", "probe_configuration"])
        for name, data, mode in (("empty", b"", 0o600),
                                 ("newline", b"\n", 0o600),
                                 ("insecure", SECRET.encode(), 0o644)):
            with self.subTest(name=name):
                directory = self.root / f"probe-{name}"
                directory.mkdir()
                path = directory / "password"
                path.write_bytes(data)
                path.chmod(mode)
                environment = dict(os.environ, ERM_SUBSONIC_TEST_DIR=str(directory))
                result = subprocess.run(args, env=environment, stdout=subprocess.PIPE,
                                        stderr=subprocess.STDOUT, timeout=10)
                self.assertEqual(0, result.returncode, result.stdout.decode(errors="replace"))
                self.assertEqual({"accepted": False, "listener": False, "service": False},
                                 json.loads(directory.joinpath("probe.json").read_text()))
                self.assertNotIn(SECRET.encode(), result.stdout)
        self.ok("ping")

    def test_19_non_utf8_content_type_does_not_crash_or_log_credentials(self):
        body = urllib.parse.urlencode(self.auth("plain") + [("f", "json")])
        connection = http.client.HTTPConnection("127.0.0.1", self.port, timeout=5)
        try:
            connection.request("POST", "/rest/ping", body=body,
                               headers={"Content-Type": "application/\xff"})
            response = connection.getresponse()
            self.assertEqual(415, response.status)
            response.read()
        finally:
            connection.close()
        self.ok("ping")
        self.assertNotIn(SECRET.encode(), self.root.joinpath("server.log").read_bytes())

    def test_20_abnormal_refresh_worker_exit_keeps_serving_old_catalog(self):
        expected = {song["id"] for song in self.songs}

        def command(value):
            staging = self.root / "control.tmp"
            staging.write_bytes(value)
            staging.replace(self.root / "control")

        def report(name):
            deadline = time.monotonic() + 5
            while time.monotonic() < deadline:
                self.assertIsNone(self.process.poll(), "server died with refresh worker")
                try:
                    return json.loads(self.root.joinpath(name).read_text())
                except (FileNotFoundError, json.JSONDecodeError):
                    time.sleep(0.02)
            self.fail(f"missing fixture report: {name}")

        command(b"block_refresh")
        self.assertTrue(report("refresh-held.json")["held"])
        self.assertTrue(self.ok("getScanStatus")["scanStatus"]["scanning"])
        self.ok("ping")
        songs = self.ok("search3", [("query", "")])["searchResult3"]["song"]
        self.assertEqual(expected, {song["id"] for song in songs})
        command(b"kill_refresh")
        self.assertEqual({"same_service": True, "loading": False, "tracks": 3,
                          "failure_recorded": True}, report("refresh-killed.json"))
        self.ok("ping")
        songs = self.ok("search3", [("query", "")])["searchResult3"]["song"]
        self.assertEqual(expected, {song["id"] for song in songs})

    @unittest.skipUnless(shutil.which("openssl"), "TLS fixture requires openssl")
    def test_21_tls_listener_authenticates_with_verified_localhost_certificate(self):
        certificate, key = self.root / "cert.pem", self.root / "key.pem"
        result = subprocess.run(["openssl", "req", "-x509", "-newkey", "rsa:2048",
            "-nodes", "-days", "1", "-subj", "/CN=localhost",
            "-addext", "subjectAltName=DNS:localhost", "-out", str(certificate),
            "-keyout", str(key)], stdout=subprocess.PIPE, stderr=subprocess.STDOUT, timeout=15)
        self.assertEqual(0, result.returncode, result.stdout.decode(errors="replace"))
        key.chmod(0o600)
        self.stop_server()
        self.start_server(tls=True)
        self.ok("ping")
        connection = http.client.HTTPSConnection("localhost", self.port,
            context=self.tls_context, timeout=5)
        try:
            connection.connect()
            self.assertIn(connection.sock.version(), ("TLSv1.2", "TLSv1.3"))
            query = urllib.parse.urlencode(self.auth() + [("f", "json")])
            connection.request("GET", "/rest/ping?" + query)
            response = connection.getresponse()
            self.assertEqual(200, response.status)
            self.assertEqual("ok", json.loads(response.read())["subsonic-response"]["status"])
        finally:
            connection.close()


if __name__ == "__main__":
    unittest.main(verbosity=2)
