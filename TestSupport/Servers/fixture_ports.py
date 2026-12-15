"""Loopback endpoints used by the fixture launcher, servers and UI test receipt."""
import os

# The app's debug directory transport also uses these read-only servers. The coordinator
# keeps them running until the last lane finishes.
READ_ONLY = {"listening": 18765, "discovery": 18820}
PRIVATE = {
    "ntp-server": 18831, "server": 18830, "publisher": 18834,
    "paged-feed": 18766, "pull-refresh": 18767, "feed-selection": 18768, "new-episodes": 18769,
    "authenticated": 18770, "downloads-controls": 18771, "preview": 18774, "auto-download": 18775,
    "download-log": 18776, "list-inbox": 18777, "playback-end": 18778, "proxy": 18790, "socks": 18791,
    "app-playback": 18803, "player-chapters": 18807, "player-buffering": 18808, "chapter-dismissal": 18809,
    "synchronization": 18812, "nextcloud": 18813, "playback-video": 59421, "playback-audio": 59431,
}


def ports(lane):
    if lane not in range(1, 5):
        raise ValueError("fixture lane must be 1 to 4")
    local = {name: port + 1000 * (lane - 1) for name, port in PRIVATE.items()}
    return {**READ_ONLY, **local}


PORTS = ports(int(os.environ.get("TEST_RUNNER_NTP_FIXTURE_LANE", "1")))

if __name__ == "__main__":
    for key, value in PORTS.items():
        print(key, value)
