from threading import Event, Thread
from unittest.mock import patch
import socket
import sys
import time
import unittest

from goblin_eye.api.server import serve
from goblin_eye.config import Settings
from goblin_eye.dashboard_instance import dashboard_instance


class DashboardRestartTests(unittest.TestCase):
    @unittest.skipUnless(sys.platform == 'win32', 'Windows dashboard handoff')
    def test_new_launch_waits_for_shutdown_and_clears_previous_signal(self):
        with socket.socket() as reservation:
            reservation.bind(('127.0.0.1', 0))
            port = reservation.getsockname()[1]
            acquired = Event()
            results = []

            def launch():
                with dashboard_instance(port) as replaced:
                    results.append(replaced())
                    acquired.set()

            with dashboard_instance(port) as replaced:
                self.assertFalse(replaced())
                worker = Thread(target=launch, daemon=True)
                worker.start()
                deadline = time.monotonic() + 5
                while not replaced() and time.monotonic() < deadline:
                    time.sleep(.01)
                self.assertTrue(replaced())
                self.assertFalse(acquired.is_set())
            worker.join(5)
            self.assertEqual(results, [False])
            with dashboard_instance(port) as restarted:
                self.assertFalse(restarted())

    def test_unrelated_listener_survives_and_browser_does_not_open(self):
        with socket.socket() as other, patch('webbrowser.open') as browser:
            other.bind(('127.0.0.1', 0))
            other.listen()
            host, port = other.getsockname()
            with dashboard_instance(port) as replaced:
                with self.assertRaisesRegex(ValueError, str(port)):
                    serve(None, Settings(host=host, port=port), replaced=replaced, open_browser=True)
            browser.assert_not_called()
            with socket.create_connection((host, port), timeout=2):
                client, _ = other.accept()
                client.close()
