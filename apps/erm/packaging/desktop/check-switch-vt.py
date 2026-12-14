"""systemd ExecCondition for the secondary greetd slot."""
from pathlib import Path
import sys

try:
    import tomllib
except ImportError:  # Python 3.10 and earlier
    tomllib = None


def uses_primary_vt(installed, packaged):
    try:
        data = installed.read_bytes()
        if tomllib is None:
            return data == packaged.read_bytes()
        vt = tomllib.loads(data.decode("utf-8"))["terminal"]["vt"]
        return type(vt) is int and vt == 1
    except (OSError, KeyError, TypeError, ValueError):
        return False


if __name__ == "__main__":
    if not uses_primary_vt(Path(sys.argv[1]), Path(sys.argv[2])):
        sys.exit("Skipping secondary ERM login: the primary VT could not be verified as tty1.")
