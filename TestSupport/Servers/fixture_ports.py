"""The loopback ports of the journeys' servers, by lane (one lane an iPhone)."""
import os

# Read-only, and in addresses the served documents and the app's debug build name.
SHARED = {"listening": 18765, "discovery": 18820}
LANE_ONE = {
    "ntp-server": 18831, "server": 18830, "authenticated": 18770, "preview": 18774, "playback-end": 18778,
    "proxy": 18790, "app-playback": 18803, "synchronization": 18812, "nextcloud": 18813, "playback-video": 59421,
}


def ports(lane):
    return {**SHARED, **{name: port + 1000 * (lane - 1) for name, port in LANE_ONE.items()}}


PORTS = ports(int(os.environ.get("NTP_FIXTURE_LANE", "1")))
