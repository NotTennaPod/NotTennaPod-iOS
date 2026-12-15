"""Each lane owns its mutable services. Discovery and listening serve read-only fixtures."""
import unittest

from fixture_ports import ports


class FixturePortsTests(unittest.TestCase):
    def test_only_the_two_read_only_services_are_shared(self):
        seen = set()
        for lane in range(1, 5):
            endpoints = ports(lane)
            self.assertEqual(endpoints["listening"], 18765)
            self.assertEqual(endpoints["discovery"], 18820)
            self.assertTrue({"ntp-server", "server", "publisher"} <= endpoints.keys())
            for name, port in endpoints.items():
                if name in ("listening", "discovery"):
                    continue
                self.assertTrue(1024 <= port < 65536, name)
                self.assertNotIn(port, seen, name)
                seen.add(port)

    def test_no_unknown_lane_falls_back_to_the_serial_services(self):
        for lane in [0, 5]:
            with self.assertRaises(ValueError):
                ports(lane)
