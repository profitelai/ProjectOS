import os
import shutil
import stat
import subprocess
import tempfile
import unittest

SCRIPT = os.path.join(os.path.dirname(__file__), "..", "install-on-nas.sh")


class InstallTests(unittest.TestCase):
    """Runs the installer against stand-ins for docker and id, so nothing is really installed."""

    def setUp(self):
        temp = tempfile.TemporaryDirectory()
        self.addCleanup(temp.cleanup)
        root = os.path.realpath(temp.name)
        self.app = os.path.join(root, "app")
        self.volume = os.path.join(root, "volume1")
        tools = os.path.join(root, "bin")
        for folder in (self.app, tools, os.path.join(self.volume, "Family Photos"), os.path.join(self.volume, "docs")):
            os.makedirs(folder)
        shutil.copy(SCRIPT, self.app)
        self.calls = os.path.join(root, "calls")
        self.tool(tools, "docker", f'echo "$@" >> "{self.calls}"')
        self.tool(tools, "id", 'echo 0')
        self.env = {"PATH": tools + os.pathsep + os.defpath, "PROJECTOS_VOLUME": self.volume,
                    "SUDO_UID": "1026", "SUDO_GID": "10"}

    def tool(self, folder, name, line):
        path = os.path.join(folder, name)
        with open(path, "w") as handle:
            handle.write(f"#!/bin/sh\n{line}\n")
        os.chmod(path, os.stat(path).st_mode | stat.S_IXUSR)

    def install(self, *answers):
        return subprocess.run(["sh", os.path.join(self.app, "install-on-nas.sh")], env=self.env, text=True,
                              input="".join(f"{a}\n" for a in answers), capture_output=True, timeout=60)

    def read(self, name):
        with open(os.path.join(self.app, name)) as handle:
            return handle.read()

    def test_installs_with_the_chosen_folders_and_keeps_secrets_private(self):
        done = self.install("Family Photos", "docs", "", "test-only-password", "test-token")
        self.assertEqual(done.returncode, 0, done.stderr)
        compose = self.read("docker-compose.yaml")
        self.assertIn(f'"{self.volume}/Family Photos:/shares/Family Photos"', compose)
        self.assertIn(f'"{self.volume}/docs:/shares/docs"', compose)
        self.assertIn('user: "1026:10"', compose)
        self.assertNotIn("test-token", compose + done.stdout + done.stderr)
        self.assertNotIn("test-only-password", compose + done.stdout + done.stderr)
        self.assertIn("CLAUDE_CODE_OAUTH_TOKEN='test-token'", self.read(".env"))
        self.assertEqual(stat.S_IMODE(os.stat(os.path.join(self.app, ".env")).st_mode), 0o600)
        with open(self.calls) as handle:
            calls = handle.read()
        self.assertIn("build --build-arg WITH_CLAUDE=1", calls)
        self.assertIn("compose up -d", calls)
        self.assertNotIn("test-token", calls)

    def test_a_missing_folder_or_short_password_stops_before_anything_is_built(self):
        for answers in (("nope", "", "test-only-password", ""), ("docs", "", "short", "")):
            self.assertNotEqual(self.install(*answers).returncode, 0)
            self.assertFalse(os.path.exists(self.calls))

    def test_without_a_token_it_installs_and_says_claude_is_not_signed_in(self):
        done = self.install("docs", "", "test-only-password", "")
        self.assertEqual(done.returncode, 0, done.stderr)
        self.assertNotIn("CLAUDE_CODE_OAUTH_TOKEN", self.read(".env"))
        self.assertIn("Claude is not signed in", done.stdout)


if __name__ == "__main__":
    unittest.main()
