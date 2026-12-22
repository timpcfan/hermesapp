import hashlib
import json
import unittest
from unittest.mock import patch

import widgets


class ClientMarkerTests(unittest.TestCase):
    def test_pilot_identity_needs_the_fork_plugin(self):
        sha = hashlib.sha256(b"test").hexdigest()
        args = {"session_id": "sess-test", "turn": {"text_sha256": sha},
                "client": {"id": "hermes-pilot", "version": "1.0", "build": "1", "os": "iOS",
                           "device": "iphone", "os_version": "26.1", "renders": ["widgets"]}}
        with patch.dict(widgets.CLIENTS, {}, clear=True), patch.dict(widgets.PLUGIN, tolerant=False):
            def accepted():
                return json.loads(widgets.command("client " + json.dumps(args)))["ok"]
            self.assertFalse(accepted())
            widgets.PLUGIN["tolerant"] = True
            self.assertTrue(accepted())
            self.assertEqual(widgets.CLIENTS["sess-test"][0]["client"]["id"], "hermes-pilot")
            args["client"]["id"] = "other"
            self.assertFalse(accepted())
            args["client"]["id"] = "hermes-app"
            self.assertTrue(accepted())
