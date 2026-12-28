import http.cookiejar
import json
import os
import sys
import tempfile
import threading
import time
import unittest
import urllib.error
import urllib.parse
import urllib.request

sys.path.insert(0, os.path.join(os.path.dirname(__file__), "..", "server"))
import files  # noqa: E402
import web  # noqa: E402

PASSWORD = "test-only-password"


class WebTests(unittest.TestCase):
    def setUp(self):
        temp = tempfile.TemporaryDirectory()
        self.addCleanup(temp.cleanup)
        self.share = os.path.join(os.path.realpath(temp.name), "share")
        os.makedirs(os.path.join(self.share, "p"))
        with open(os.path.join(self.share, "p", "a.txt"), "w") as handle:
            handle.write("one")
        server = web.create_server(files.Roots({"Share": self.share}), PASSWORD, "127.0.0.1", 0)
        thread = threading.Thread(target=server.serve_forever, daemon=True)
        thread.start()
        self.addCleanup(server.server_close)
        self.addCleanup(server.shutdown)
        self.app = server.RequestHandlerClass.app
        self.base = f"http://127.0.0.1:{server.server_address[1]}"
        self.browser = urllib.request.build_opener(urllib.request.HTTPCookieProcessor(http.cookiejar.CookieJar()))

    def call(self, path, body=None, header=True):
        headers = {"Content-Type": "application/json"}
        if header:
            headers["X-ProjectOS"] = "1"
        data = None if body is None else json.dumps(body).encode()
        request = urllib.request.Request(self.base + path, data=data, headers=headers)
        try:
            with self.browser.open(request, timeout=5) as response:
                raw = response.read()
                return response.status, raw, response.headers
        except urllib.error.HTTPError as problem:
            with problem:
                return problem.code, problem.read(), problem.headers

    def api(self, path, body=None, **options):
        status, raw, _ = self.call(path, body, **options)
        return status, json.loads(raw)

    def login(self):
        self.assertEqual(self.api("/api/login", {"password": PASSWORD})[0], 200)

    def finish(self, job):
        for _ in range(200):
            state = self.api(f"/api/job?id={job}")[1]
            if state["state"] in ("done", "failed"):
                return state
            time.sleep(0.01)
        self.fail("job did not finish")

    def test_asking_claude_needs_a_sign_in(self):
        self.assertEqual(self.api("/api/claude")[0], 401)
        self.assertEqual(self.api("/api/ask", {"question": "hi"})[0], 401)

    def test_claude_is_off_when_the_cli_is_not_there(self):
        self.app.claude = None
        self.login()
        self.assertEqual(self.api("/api/claude")[1], {"available": False})
        status, body = self.api("/api/ask", {"question": "hi", "panels": {}})
        self.assertEqual(status, 400)
        self.assertIn("install-on-nas.sh", body["error"])

    def test_nothing_is_shown_before_signing_in(self):
        self.assertEqual(self.api("/api/list?path=Share")[0], 401)
        self.assertEqual(self.api("/api/delete", {"paths": ["Share/p"]})[0], 401)
        self.assertTrue(os.path.exists(os.path.join(self.share, "p")))

    def test_a_wrong_password_is_refused_and_guessing_is_slowed(self):
        for _ in range(5):
            self.assertEqual(self.api("/api/login", {"password": "nope"})[0], 401)
        self.assertEqual(self.api("/api/login", {"password": PASSWORD})[0], 429)

    def test_the_page_itself_loads_and_forbids_outside_scripts(self):
        status, raw, headers = self.call("/")
        self.assertEqual(status, 200)
        self.assertIn(b"ProjectOS", raw)
        self.assertIn("default-src 'self'", headers["Content-Security-Policy"])

    def test_only_the_three_page_files_are_served(self):
        for path in ("/../server/web.py", "/server/web.py", "/nothing"):
            self.assertEqual(self.call(path)[0], 404, path)

    def test_listing_after_sign_in(self):
        self.login()
        status, body = self.api("/api/list?path=Share")
        self.assertEqual((status, [i["name"] for i in body["items"]]), (200, ["p"]))

    def test_a_change_without_the_app_header_is_refused(self):
        self.login()
        self.assertEqual(self.api("/api/delete", {"paths": ["Share/p"]}, header=False)[0], 403)
        self.assertTrue(os.path.exists(os.path.join(self.share, "p")))

    def test_a_path_outside_the_shares_gives_a_plain_message(self):
        self.login()
        status, body = self.api("/api/list?path=Share/../..")
        self.assertEqual(status, 400)
        self.assertNotIn(self.share, body["error"])

    def test_copy_runs_as_a_job_with_a_result(self):
        self.login()
        os.makedirs(os.path.join(self.share, "dest"))
        status, body = self.api("/api/copy", {"sources": ["Share/p"], "destination": "Share/dest"})
        self.assertEqual(status, 202)
        state = self.finish(body["job"])
        self.assertEqual((state["state"], state["result"]["done"]), ("done", 1))
        self.assertTrue(os.path.exists(os.path.join(self.share, "dest", "p", "a.txt")))

    def test_a_refused_job_reports_why(self):
        self.login()
        _, body = self.api("/api/copy", {"sources": ["Share/p"], "destination": "Share"})
        state = self.finish(body["job"])
        self.assertEqual(state["state"], "failed")
        self.assertIn("same", state["error"])

    def test_malformed_requests_are_refused(self):
        self.login()
        for body in ({"paths": "Share/p"}, {"paths": [1]}, {}, []):
            self.assertEqual(self.api("/api/delete", body)[0], 400, body)

    def test_download_is_never_shown_as_a_web_page(self):
        self.login()
        status, raw, headers = self.call("/api/download?path=" + urllib.parse.quote("Share/p/a.txt"))
        self.assertEqual((status, raw), (200, b"one"))
        self.assertTrue(headers["Content-Disposition"].startswith("attachment"))
        self.assertEqual(headers["Content-Type"], "application/octet-stream")


class ShareTests(unittest.TestCase):
    MOUNTS = "\n".join([
        "1 0 0:1 / / rw - overlay overlay rw",
        "2 1 0:2 / /proc rw - proc proc rw",
        "3 1 0:3 / /dev/shm rw - tmpfs shm rw",
        "4 1 8:1 /a /etc/hosts rw - ext4 /dev/sda rw",
        "5 1 8:1 /b /volume1/My\\040Projects rw - btrfs /dev/sdb rw",
        "6 1 8:1 /c /volume2/photos rw - btrfs /dev/sdb rw",
        "7 1 8:1 /d /volume1/photos rw - btrfs /dev/sdb rw",
    ])

    def test_folders_handed_to_the_container_become_shares(self):
        self.assertEqual(web.mounted_shares(self.MOUNTS), {
            "My Projects": "/volume1/My Projects",
            "photos": "/volume1/photos",
            "photos (2)": "/volume2/photos",
        })

    def test_shares_can_be_named_by_hand(self):
        self.assertEqual(web.configured_shares({"PROJECTOS_SHARES": "A=/x/a; B=/x/b"}, ""), {"A": "/x/a", "B": "/x/b"})


if __name__ == "__main__":
    unittest.main()
