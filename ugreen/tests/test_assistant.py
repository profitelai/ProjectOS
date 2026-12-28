import json
import os
import stat
import sys
import tempfile
import unittest

sys.path.insert(0, os.path.join(os.path.dirname(__file__), "..", "server"))
import assistant  # noqa: E402
import files  # noqa: E402

FAKE = """#!{python}
import json, os, sys
asked = sys.stdin.read()
with open({record!r}, "w") as handle:
    json.dump({{"args": sys.argv[1:], "env": dict(os.environ), "stdin": asked}}, handle)
print({output!r})
sys.exit({code})
"""


class AssistantTests(unittest.TestCase):
    def setUp(self):
        temp = tempfile.TemporaryDirectory()
        self.addCleanup(temp.cleanup)
        self.root = os.path.realpath(temp.name)
        share = os.path.join(self.root, "share")
        os.makedirs(os.path.join(share, "sub"))
        for name in ("report.pdf", "notes.txt"):
            with open(os.path.join(share, name), "w") as handle:
                handle.write("SECRET CONTENTS")
        self.roots = files.Roots({"Share": share})
        self.record = os.path.join(self.root, "record.json")

    def cli(self, result="Fine.", code=0, is_error=False):
        path = os.path.join(self.root, "claude")
        output = json.dumps({"type": "result", "result": result, "is_error": is_error})
        with open(path, "w") as handle:
            handle.write(FAKE.format(python=sys.executable, record=self.record, output=output, code=code))
        os.chmod(path, os.stat(path).st_mode | stat.S_IXUSR)
        return path

    def request(self, **changes):
        body = {"question": "tick the pdf", "model": "haiku", "share": True,
                "panels": {"left": {"path": "Share", "ticked": ["notes.txt"]}, "right": {"path": "", "ticked": []}}}
        return {**body, **changes}

    def ran(self):
        with open(self.record) as handle:
            return json.load(handle)

    def prompt(self):
        return self.ran()["stdin"]

    def test_claude_gets_names_and_ticks_but_never_contents(self):
        assistant.ask(self.roots, self.cli(), self.request(), {})
        self.assertIn("[x] notes.txt", self.prompt())
        self.assertIn("[ ] report.pdf", self.prompt())
        self.assertIn("tick the pdf", self.prompt())
        self.assertNotIn("SECRET CONTENTS", self.prompt())

    def test_a_long_conversation_still_reaches_the_cli(self):
        history = [{"role": "user", "text": "x" * 4000}] * 40
        answer = assistant.ask(self.roots, self.cli(), self.request(history=history), {})
        self.assertEqual(answer["reply"], "Fine.")
        self.assertNotIn("x" * 100, " ".join(self.ran()["args"]))

    def test_nothing_about_the_folders_is_sent_when_sharing_is_off(self):
        assistant.ask(self.roots, self.cli(), self.request(share=False), {})
        self.assertNotIn("report.pdf", self.prompt())
        self.assertNotIn("Share", self.prompt())

    def test_a_folder_outside_the_shares_is_refused(self):
        panels = {"left": {"path": "Share/../..", "ticked": []}, "right": {"path": "", "ticked": []}}
        with self.assertRaises(files.Refused):
            assistant.ask(self.roots, self.cli(), self.request(panels=panels), {})

    def test_no_tools_and_no_api_key_reach_the_cli(self):
        environment = {"ANTHROPIC_API_KEY": "test-key", "CLAUDE_CODE_OAUTH_TOKEN": "test-token", "PATH": os.defpath}
        assistant.ask(self.roots, self.cli(), self.request(), environment)
        run = self.ran()
        self.assertEqual(run["args"][run["args"].index("--tools") + 1], "")
        self.assertNotIn("ANTHROPIC_API_KEY", run["env"])
        self.assertEqual(run["env"]["CLAUDE_CODE_OAUTH_TOKEN"], "test-token")
        self.assertIn("ANTHROPIC_API_KEY", environment, "the caller's own settings are left alone")

    def test_only_the_view_actions_come_back(self):
        reply = ('Ticked it.\n<projectos>{"action":"mark","side":"left","pattern":"*.pdf"}</projectos>\n'
                 '<projectos>{"action":"delete","side":"left"}</projectos>\n'
                 '<projectos>{"action":"sort","side":"middle","by":"size"}</projectos>\n'
                 '<projectos>not json</projectos>')
        answer = assistant.ask(self.roots, self.cli(reply), self.request(), {})
        self.assertEqual(answer["reply"], "Ticked it.")
        self.assertEqual(answer["actions"], [{"action": "mark", "side": "left", "pattern": "*.pdf"}])

    def test_a_sign_in_problem_is_explained(self):
        with self.assertRaises(files.Refused) as caught:
            assistant.ask(self.roots, self.cli("OAuth token has expired", code=1, is_error=True), self.request(), {})
        self.assertIn("claude setup-token", str(caught.exception))

    def test_without_the_cli_it_says_so(self):
        with self.assertRaises(files.Refused):
            assistant.ask(self.roots, None, self.request(), {})

    def test_an_empty_or_unknown_request_is_refused(self):
        for changes in ({"question": "  "}, {"question": 5}, {"panels": []}):
            with self.assertRaises(files.Refused):
                assistant.ask(self.roots, self.cli(), self.request(**changes), {})


if __name__ == "__main__":
    unittest.main()
